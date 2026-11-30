-- Apply after ddz.sql and history.sql, also on existing installations.
BEGIN;

-- Existing board settlements earned one point per win and lost one per loss.
ALTER TABLE wzq_private.daily_scores ADD COLUMN IF NOT EXISTS points bigint;
UPDATE wzq_private.daily_scores SET points = wins::bigint - losses WHERE points IS NULL;
ALTER TABLE wzq_private.daily_scores ALTER COLUMN points SET NOT NULL;

CREATE OR REPLACE FUNCTION wzq_private.record_board_match(
    p_id text, p_finished_at bigint, p_winner integer, p_players jsonb, p_game text
) RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
    match_day date := (to_timestamp(p_finished_at) AT TIME ZONE 'Asia/Shanghai')::date;
    win_points integer := CASE p_game WHEN 'go' THEN 10 WHEN 'gomoku' THEN 1 END;
BEGIN
    IF win_points IS NULL OR p_id !~ '^[a-f0-9]{32}$' OR jsonb_array_length(p_players) <> 2
        OR p_winner NOT IN (1, 2) THEN
        RAISE EXCEPTION 'Invalid ranked board match';
    END IF;
    INSERT INTO wzq_private.ranked_matches(id, day) VALUES (p_id, match_day) ON CONFLICT DO NOTHING;
    IF NOT FOUND THEN RETURN; END IF;

    WITH results AS (
        SELECT (player->>'id')::bigint AS user_id, max(player->>'name') AS name,
            count(*) FILTER (WHERE seat=p_winner)::integer AS wins,
            count(*) FILTER (WHERE seat<>p_winner)::integer AS losses
        FROM jsonb_array_elements(p_players) WITH ORDINALITY AS seats(player,seat)
        WHERE player <> 'null'::jsonb GROUP BY (player->>'id')::bigint
    )
    INSERT INTO wzq_private.daily_scores AS s(day,user_id,name,wins,losses,points)
    SELECT match_day,user_id,name,wins,losses,wins*win_points-losses FROM results
    ON CONFLICT (day,user_id) DO UPDATE SET name=excluded.name, wins=s.wins+excluded.wins,
        losses=s.losses+excluded.losses, points=s.points+excluded.points;
END $$;

-- Original four-argument RPC used by Gomoku clients.
CREATE OR REPLACE FUNCTION wzq_api.record_ranked_match(
    p_id text, p_finished_at bigint, p_winner integer, p_players jsonb
) RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog AS $$
    SELECT wzq_private.record_board_match(p_id,p_finished_at,p_winner,p_players,'gomoku')
$$;

CREATE OR REPLACE VIEW wzq_private.combined_scores AS
SELECT day, user_id, max(name) AS name, sum(wins)::bigint AS wins,
    sum(losses)::bigint AS losses, sum(points)::bigint AS points
FROM (
    SELECT day, user_id, name, wins, losses, points FROM wzq_private.daily_scores
    UNION ALL
    SELECT day, user_id, name, wins, games - wins, points FROM wzq_private.ddz_daily_scores
) games GROUP BY day, user_id;

CREATE TABLE IF NOT EXISTS wzq_private.wallets (
    user_id bigint PRIMARY KEY,
    balance bigint NOT NULL
);

-- Hold writers through the backfill and trigger installation. Re-running the migration
-- must preserve balances that already include redemptions.
LOCK TABLE wzq_private.daily_scores, wzq_private.ddz_daily_scores IN SHARE ROW EXCLUSIVE MODE;
INSERT INTO wzq_private.wallets
SELECT user_id, sum(points)::bigint FROM wzq_private.combined_scores GROUP BY user_id
ON CONFLICT DO NOTHING;

CREATE OR REPLACE FUNCTION wzq_private.credit_wallet() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE delta bigint;
BEGIN
    delta := NEW.points - coalesce(OLD.points, 0);
    INSERT INTO wzq_private.wallets AS w VALUES (NEW.user_id, delta)
    ON CONFLICT (user_id) DO UPDATE SET balance = w.balance + excluded.balance;
    RETURN NULL;
END $$;
CREATE OR REPLACE TRIGGER wallet_credit AFTER INSERT OR UPDATE ON wzq_private.daily_scores
FOR EACH ROW EXECUTE FUNCTION wzq_private.credit_wallet();
CREATE OR REPLACE TRIGGER wallet_credit AFTER INSERT OR UPDATE ON wzq_private.ddz_daily_scores
FOR EACH ROW EXECUTE FUNCTION wzq_private.credit_wallet();

CREATE OR REPLACE FUNCTION wzq_api.daily_leaderboard(p_viewer bigint) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
    WITH today AS (SELECT (statement_timestamp() AT TIME ZONE 'Asia/Shanghai')::date AS day),
    ranked AS (
        SELECT s.*, wins+losses AS games, row_number() OVER (ORDER BY points DESC, wins DESC, user_id) AS rank
        FROM wzq_private.combined_scores s JOIN today USING (day)
    ), rows AS (SELECT user_id, rank, to_jsonb(ranked)-'day'-'user_id' AS payload FROM ranked)
    SELECT jsonb_build_object('day', (SELECT day FROM today),
        'entries', coalesce((SELECT jsonb_agg(payload ORDER BY rank) FROM rows WHERE rank<=20), '[]'::jsonb),
        'you', (SELECT payload FROM rows WHERE user_id=p_viewer))
$$;
CREATE OR REPLACE FUNCTION wzq_api.previous_day_champion() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
    WITH calendar AS (SELECT (statement_timestamp() AT TIME ZONE 'Asia/Shanghai')::date AS today)
    SELECT jsonb_build_object('day', today-1,
        'validUntil', extract(epoch FROM ((today+1)::timestamp AT TIME ZONE 'Asia/Shanghai'))::bigint,
        'winner', (SELECT jsonb_build_object('name', name, 'points', points) FROM wzq_private.combined_scores
            WHERE day=today-1 ORDER BY points DESC, wins DESC, user_id LIMIT 1))
    FROM calendar
$$;

-- The local outbox retries this whole transaction. Match IDs make settlement idempotent.
CREATE OR REPLACE FUNCTION wzq_api.save_scored_events(p_events jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE e jsonb; players jsonb; finished bigint;
BEGIN
    PERFORM wzq_api.save_game_events(p_events);
    FOR e IN SELECT value FROM jsonb_array_elements(p_events)
        WHERE value->>'status'='finished' AND value ? 'rankedPlayers' LOOP
        finished := (e->>'at')::bigint / 1000;
        IF e->'match'->>'game' = 'ddz' THEN
            SELECT jsonb_agg(CASE WHEN player='null' THEN player ELSE player || jsonb_build_object(
                'delta', e->'detail'->'deltas'->(seat::int-1),
                'won', ((seat-1)=(e->'detail'->>'landlord')::int) =
                       ((e->'detail'->>'winnerSeat')::int=(e->'detail'->>'landlord')::int)) END ORDER BY seat)
            INTO players FROM jsonb_array_elements(e->'rankedPlayers') WITH ORDINALITY AS p(player, seat);
            PERFORM wzq_api.record_ddz_match(e->'match'->>'id', finished, players);
        ELSE
            PERFORM wzq_private.record_board_match(e->'match'->>'id', finished,
                (e->'detail'->>'winner')::int, e->'rankedPlayers', e->'match'->>'game');
        END IF;
    END LOOP;
END $$;

CREATE TABLE IF NOT EXISTS wzq_private.prizes (
    id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name text NOT NULL CHECK (length(trim(name)) BETWEEN 1 AND 80),
    category text NOT NULL CHECK (length(trim(category)) BETWEEN 1 AND 40),
    description text NOT NULL CHECK (length(description)<=500),
    cost integer NOT NULL CHECK (cost>0),
    stock integer CHECK (stock>=0),
    active boolean NOT NULL,
    version bigint NOT NULL DEFAULT 1
);
CREATE TABLE IF NOT EXISTS wzq_private.redemptions (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id bigint NOT NULL,
    request_id uuid NOT NULL,
    prize_id integer NOT NULL REFERENCES wzq_private.prizes,
    name text NOT NULL,
    category text NOT NULL,
    cost integer NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    fulfilled_at timestamptz,
    UNIQUE(user_id, request_id)
);
CREATE INDEX IF NOT EXISTS redemptions_by_user ON wzq_private.redemptions(user_id, id DESC);

CREATE OR REPLACE FUNCTION wzq_api.prize_catalog(p_user bigint, p_admin boolean) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
    SELECT jsonb_build_object('balance', CASE WHEN p_user IS NOT NULL THEN
        coalesce((SELECT balance FROM wzq_private.wallets WHERE user_id=p_user),0) END,
        'prizes', coalesce((SELECT jsonb_agg(to_jsonb(p) ORDER BY active DESC,id)
            FROM wzq_private.prizes p WHERE active OR p_admin), '[]'::jsonb))
$$;
CREATE OR REPLACE FUNCTION wzq_api.reward_orders(p_user bigint, p_before bigint) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
    SELECT coalesce(jsonb_agg(to_jsonb(o) ORDER BY id DESC),'[]'::jsonb) FROM (
        SELECT id, user_id, name, category, cost, created_at, fulfilled_at FROM wzq_private.redemptions
        WHERE (p_user IS NULL OR user_id=p_user) AND (p_before IS NULL OR id<p_before)
        ORDER BY id DESC LIMIT 26
    ) o
$$;
CREATE OR REPLACE FUNCTION wzq_api.save_prize(p_id integer, p_version bigint, p_name text, p_category text,
    p_description text, p_cost integer, p_stock integer, p_active boolean) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
BEGIN
    IF p_id IS NULL THEN
        INSERT INTO wzq_private.prizes(name, category, description, cost, stock, active)
            VALUES (trim(p_name),trim(p_category),p_description,p_cost,p_stock,p_active);
    ELSE
        UPDATE wzq_private.prizes SET name=trim(p_name), category=trim(p_category), description=p_description, cost=p_cost,
            stock=p_stock, active=p_active, version=version+1 WHERE id=p_id AND version=p_version;
        IF NOT FOUND THEN RETURN '{"error":"奖品已发生变化，请刷新后重新编辑。"}'; END IF;
    END IF;
    RETURN '{"ok":true}';
END $$;
CREATE OR REPLACE FUNCTION wzq_api.redeem_prize(p_user bigint, p_request uuid, p_prize integer, p_cost integer)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE prize wzq_private.prizes; receipt wzq_private.redemptions; available bigint;
BEGIN
    SELECT balance INTO available FROM wzq_private.wallets WHERE user_id=p_user FOR UPDATE;
    IF NOT FOUND THEN RETURN '{"error":"可用积分不足。"}'; END IF;
    SELECT * INTO receipt FROM wzq_private.redemptions WHERE user_id=p_user AND request_id=p_request;
    IF FOUND THEN
        IF receipt.prize_id<>p_prize OR receipt.cost<>p_cost THEN RETURN '{"error":"兑换请求与原订单不符。"}'; END IF;
        RETURN jsonb_build_object('id',receipt.id);
    END IF;
    SELECT * INTO prize FROM wzq_private.prizes WHERE id=p_prize FOR UPDATE;
    IF NOT FOUND OR NOT prize.active THEN RETURN '{"error":"奖品已下架。"}'; END IF;
    IF prize.cost<>p_cost THEN RETURN '{"error":"兑换积分已调整，请核对新价格。"}'; END IF;
    IF prize.stock=0 THEN RETURN '{"error":"奖品已兑完。"}'; END IF;
    IF available<prize.cost THEN RETURN '{"error":"可用积分不足。"}'; END IF;
    UPDATE wzq_private.wallets SET balance=balance-prize.cost WHERE user_id=p_user;
    UPDATE wzq_private.prizes SET stock=stock-1, version=version+1 WHERE id=p_prize AND stock IS NOT NULL;
    INSERT INTO wzq_private.redemptions(user_id,request_id,prize_id,name,category,cost)
        VALUES(p_user,p_request,prize.id,prize.name,prize.category,prize.cost) RETURNING * INTO receipt;
    RETURN jsonb_build_object('id',receipt.id);
END $$;
CREATE OR REPLACE FUNCTION wzq_api.fulfill_reward(p_id bigint) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
BEGIN
    UPDATE wzq_private.redemptions SET fulfilled_at=coalesce(fulfilled_at,now()) WHERE id=p_id;
    IF NOT FOUND THEN RETURN '{"error":"找不到该兑换记录。"}'; END IF;
    RETURN '{"ok":true}';
END $$;

REVOKE ALL ON FUNCTION wzq_api.save_scored_events(jsonb), wzq_api.prize_catalog(bigint,boolean),
    wzq_api.reward_orders(bigint,bigint), wzq_api.save_prize(integer,bigint,text,text,text,integer,integer,boolean),
    wzq_api.redeem_prize(bigint,uuid,integer,integer), wzq_api.fulfill_reward(bigint) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION wzq_api.save_scored_events(jsonb), wzq_api.prize_catalog(bigint,boolean),
    wzq_api.reward_orders(bigint,bigint), wzq_api.save_prize(integer,bigint,text,text,text,integer,integer,boolean),
    wzq_api.redeem_prize(bigint,uuid,integer,integer), wzq_api.fulfill_reward(bigint) TO wzq_app;
NOTIFY pgrst, 'reload schema';
COMMIT;
