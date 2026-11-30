-- Apply after ddz.sql and history.sql, also on existing installations.
BEGIN;

-- Existing board settlements earned one point per win and lost one per loss.
ALTER TABLE wzq_private.daily_scores ADD COLUMN IF NOT EXISTS points bigint;
UPDATE wzq_private.daily_scores SET points = wins::bigint - losses WHERE points IS NULL;
ALTER TABLE wzq_private.daily_scores ALTER COLUMN points SET NOT NULL;

CREATE TABLE IF NOT EXISTS wzq_private.game_point_rules (
    game text NOT NULL CHECK (game IN ('gomoku','go','xiangqi','junqi','ddz')),
    effective_at bigint NOT NULL,
    win_points integer NOT NULL CHECK (win_points>=0),
    PRIMARY KEY (game, effective_at)
);
INSERT INTO wzq_private.game_point_rules VALUES
    ('gomoku',0,1),('go',0,10),('xiangqi',0,10),('junqi',0,1),('ddz',0,1)
ON CONFLICT DO NOTHING;

CREATE OR REPLACE FUNCTION wzq_private.game_win_points(p_game text, p_at bigint) RETURNS integer
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
    SELECT win_points FROM wzq_private.game_point_rules
    WHERE game=p_game AND effective_at<=p_at ORDER BY effective_at DESC LIMIT 1
$$;

CREATE OR REPLACE FUNCTION wzq_api.game_point_rules() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
    SELECT jsonb_object_agg(game, win_points) FROM (
        SELECT DISTINCT ON (game) game, win_points FROM wzq_private.game_point_rules
        ORDER BY game, effective_at DESC
    ) rules
$$;

CREATE OR REPLACE FUNCTION wzq_api.save_game_point_rule(p_game text, p_points integer) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
BEGIN
    IF p_game IS NULL OR p_game NOT IN ('gomoku','go','xiangqi','junqi','ddz')
        OR p_points IS NULL OR p_points<0 THEN
        RETURN '{"error":"请选择游戏并输入非负整数积分。"}';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtext('wzq.score_checks'));
    INSERT INTO wzq_private.game_point_rules VALUES
        (p_game, floor(extract(epoch FROM clock_timestamp())*1000)::bigint, p_points)
    ON CONFLICT (game,effective_at) DO UPDATE SET win_points=excluded.win_points;
    RETURN '{"ok":true}';
END $$;

CREATE OR REPLACE FUNCTION wzq_private.record_board_match(
    p_id text, p_finished_at bigint, p_winner integer, p_players jsonb, p_game text
) RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
    match_day date := (to_timestamp(p_finished_at / 1000.0) AT TIME ZONE 'Asia/Shanghai')::date;
    win_points integer := wzq_private.game_win_points(p_game,p_finished_at);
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
    SELECT match_day,user_id,name,wins,losses,wins::bigint*win_points FROM results ORDER BY user_id
    ON CONFLICT (day,user_id) DO UPDATE SET name=excluded.name, wins=s.wins+excluded.wins,
        losses=s.losses+excluded.losses, points=s.points+excluded.points;
END $$;

-- Original four-argument RPC used by Gomoku clients.
CREATE OR REPLACE FUNCTION wzq_api.record_ranked_match(
    p_id text, p_finished_at bigint, p_winner integer, p_players jsonb
) RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog AS $$
    SELECT wzq_private.record_board_match(p_id,p_finished_at*1000,p_winner,p_players,'gomoku')
$$;

CREATE OR REPLACE FUNCTION wzq_api.record_ddz_match(
    p_id text, p_finished_at bigint, p_players jsonb
) RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog AS $$
    SELECT wzq_private.record_ddz_match(p_id,p_finished_at,p_players,
        wzq_private.game_win_points('ddz',p_finished_at*1000))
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
ALTER TABLE wzq_private.wallets ADD COLUMN IF NOT EXISTS name text;
ALTER TABLE wzq_private.wallets ADD COLUMN IF NOT EXISTS profile_at bigint;

-- Hold writers through the backfill and trigger installation. Re-running the migration
-- must preserve balances that already include redemptions.
LOCK TABLE wzq_private.daily_scores, wzq_private.ddz_daily_scores IN SHARE ROW EXCLUSIVE MODE;
INSERT INTO wzq_private.wallets(user_id,balance)
SELECT user_id, sum(points)::bigint FROM wzq_private.combined_scores GROUP BY user_id
ON CONFLICT DO NOTHING;
UPDATE wzq_private.wallets w SET name=recent.name FROM (
    SELECT DISTINCT ON (user_id) user_id,name FROM wzq_private.combined_scores ORDER BY user_id,day DESC
) recent WHERE recent.user_id=w.user_id AND w.name IS NULL;

CREATE OR REPLACE FUNCTION wzq_private.credit_wallet() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE delta bigint;
BEGIN
    delta := NEW.points - coalesce(OLD.points, 0);
    INSERT INTO wzq_private.wallets AS w(user_id,balance,name) VALUES (NEW.user_id,delta,NEW.name)
    ON CONFLICT (user_id) DO UPDATE SET balance=w.balance+excluded.balance,
        name=CASE WHEN w.profile_at IS NULL THEN excluded.name ELSE w.name END;
    RETURN NULL;
END $$;
CREATE OR REPLACE TRIGGER wallet_credit AFTER INSERT OR UPDATE ON wzq_private.daily_scores
FOR EACH ROW EXECUTE FUNCTION wzq_private.credit_wallet();
CREATE OR REPLACE TRIGGER wallet_credit AFTER INSERT OR UPDATE ON wzq_private.ddz_daily_scores
FOR EACH ROW EXECUTE FUNCTION wzq_private.credit_wallet();

CREATE TABLE IF NOT EXISTS wzq_private.point_adjustments (
    user_id bigint NOT NULL REFERENCES wzq_private.wallets,
    request_id uuid NOT NULL,
    admin_id bigint NOT NULL,
    delta integer NOT NULL CHECK (delta<>0),
    reason text NOT NULL CHECK (length(trim(reason)) BETWEEN 1 AND 200),
    balance bigint NOT NULL,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (user_id, request_id)
);
CREATE INDEX IF NOT EXISTS point_adjustments_by_user ON wzq_private.point_adjustments(user_id, created_at DESC);

CREATE OR REPLACE FUNCTION wzq_api.point_users(p_search text, p_after bigint) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
    SELECT coalesce(jsonb_agg(jsonb_build_object('id',user_id,'name',name,'balance',balance::text)
        ORDER BY user_id), '[]'::jsonb) FROM (
        SELECT user_id,name,balance FROM wzq_private.wallets
        WHERE user_id>coalesce(p_after,0) AND (p_search='' OR user_id::text=p_search
            OR strpos(lower(coalesce(name,'')),lower(p_search))>0)
        ORDER BY user_id LIMIT 26
    ) page
$$;

CREATE OR REPLACE FUNCTION wzq_api.point_adjustments(p_user bigint) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
    SELECT coalesce(jsonb_agg((to_jsonb(recent)-'request_id') || jsonb_build_object('balance',balance::text)
        ORDER BY created_at DESC, request_id DESC), '[]'::jsonb) FROM (
        SELECT admin_id,delta,reason,balance,created_at,request_id FROM wzq_private.point_adjustments
        WHERE user_id=p_user ORDER BY created_at DESC, request_id DESC LIMIT 20
    ) recent
$$;

CREATE OR REPLACE FUNCTION wzq_api.adjust_points(
    p_user bigint, p_admin bigint, p_request uuid, p_delta integer, p_reason text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE
    available bigint;
    saved wzq_private.point_adjustments;
BEGIN
    IF p_admin IS NULL OR p_admin<=0 OR p_request IS NULL OR p_delta IS NULL OR p_delta=0
        OR p_reason IS NULL OR length(trim(p_reason)) NOT BETWEEN 1 AND 200 THEN
        RETURN '{"error":"请输入非零整数积分和调整原因。"}';
    END IF;
    SELECT balance INTO available FROM wzq_private.wallets WHERE user_id=p_user FOR UPDATE;
    IF NOT FOUND THEN RETURN '{"error":"找不到这个平台用户。"}'; END IF;
    SELECT * INTO saved FROM wzq_private.point_adjustments WHERE user_id=p_user AND request_id=p_request;
    IF FOUND THEN
        IF saved.admin_id<>p_admin OR saved.delta<>p_delta OR saved.reason<>trim(p_reason) THEN
            RETURN '{"error":"这次调整与已提交的记录不一致。"}';
        END IF;
        RETURN jsonb_build_object('balance',saved.balance::text);
    END IF;
    IF p_delta<0 AND available<-(p_delta::bigint) THEN
        RETURN '{"error":"该用户的可用积分不足，无法扣除。"}';
    END IF;
    available := available+p_delta;
    UPDATE wzq_private.wallets SET balance=available WHERE user_id=p_user;
    INSERT INTO wzq_private.point_adjustments(user_id,request_id,admin_id,delta,reason,balance)
        VALUES (p_user,p_request,p_admin,p_delta,trim(p_reason),available);
    RETURN jsonb_build_object('balance',available::text);
END $$;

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

CREATE OR REPLACE FUNCTION wzq_private.save_history_batch(p_events jsonb) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE e jsonb;
BEGIN
    PERFORM wzq_api.save_game_events(jsonb_path_query_array(p_events, '$[*] ? (exists(@.match))'));
    FOR e IN SELECT value FROM jsonb_array_elements(p_events) WHERE value ? 'account' LOOP
        INSERT INTO wzq_private.wallets AS w(user_id,balance,name,profile_at)
            VALUES ((e->'account'->>'id')::bigint,0,e->'account'->>'name',(e->>'at')::bigint)
        ON CONFLICT (user_id) DO UPDATE SET name=excluded.name,profile_at=excluded.profile_at
        WHERE w.profile_at IS NULL OR w.profile_at<excluded.profile_at;
    END LOOP;
END $$;

-- The local outbox retries this whole transaction. Match IDs make settlement idempotent.
CREATE OR REPLACE FUNCTION wzq_api.save_scored_events(p_events jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE e jsonb; players jsonb; finished bigint;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('wzq.score_checks'));
    PERFORM wzq_private.save_history_batch(p_events);
    FOR e IN SELECT value FROM jsonb_array_elements(p_events)
        WHERE value->>'status'='finished' AND value ? 'rankedPlayers' LOOP
        finished := (e->>'at')::bigint;
        IF e->'match'->>'game' = 'ddz' THEN
            SELECT jsonb_agg(CASE WHEN player='null' THEN player ELSE player || jsonb_build_object(
                'delta', e->'detail'->'deltas'->(seat::int-1),
                'won', ((seat-1)=(e->'detail'->>'landlord')::int) =
                       ((e->'detail'->>'winnerSeat')::int=(e->'detail'->>'landlord')::int)) END ORDER BY seat)
            INTO players FROM jsonb_array_elements(e->'rankedPlayers') WITH ORDINALITY AS p(player, seat);
            PERFORM wzq_private.record_ddz_match(e->'match'->>'id',finished/1000,players,
                wzq_private.game_win_points('ddz',finished));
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

CREATE TABLE IF NOT EXISTS wzq_private.reward_codes (
    code text PRIMARY KEY CHECK (length(code) BETWEEN 1 AND 128 AND code !~ '[[:space:][:cntrl:]]'),
    prize_id integer NOT NULL REFERENCES wzq_private.prizes,
    redemption_id bigint UNIQUE REFERENCES wzq_private.redemptions
);
CREATE INDEX IF NOT EXISTS unused_reward_codes ON wzq_private.reward_codes(prize_id, code)
    WHERE redemption_id IS NULL;

CREATE OR REPLACE FUNCTION wzq_api.prize_catalog(p_user bigint, p_admin boolean) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
    SELECT jsonb_build_object('balance', CASE WHEN p_user IS NOT NULL THEN
        coalesce((SELECT balance FROM wzq_private.wallets WHERE user_id=p_user),0) END,
        'prizes', coalesce((SELECT jsonb_agg(to_jsonb(p) || jsonb_build_object('stock',
            CASE WHEN p.category='兑换券' THEN (
                SELECT count(*) FROM wzq_private.reward_codes c WHERE c.prize_id=p.id AND c.redemption_id IS NULL
            ) ELSE p.stock END) ORDER BY active DESC,id)
            FROM wzq_private.prizes p WHERE active OR p_admin), '[]'::jsonb))
$$;
CREATE OR REPLACE FUNCTION wzq_api.reward_orders(p_user bigint, p_before bigint) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
    SELECT coalesce(jsonb_agg(to_jsonb(o) || jsonb_strip_nulls(jsonb_build_object('code',c.code))
        ORDER BY o.id DESC),'[]'::jsonb) FROM (
        SELECT id, user_id, name, category, cost, created_at, fulfilled_at FROM wzq_private.redemptions
        WHERE (p_user IS NULL OR user_id=p_user) AND (p_before IS NULL OR id<p_before)
        ORDER BY id DESC LIMIT 26
    ) o
    LEFT JOIN wzq_private.reward_codes c ON o.id=c.redemption_id AND p_user IS NOT NULL
$$;
CREATE OR REPLACE FUNCTION wzq_api.save_prize_with_codes(p_id integer, p_version bigint, p_name text, p_category text,
    p_description text, p_cost integer, p_stock integer, p_active boolean, p_codes text[]) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE
    saved_prize integer := p_id;
    imported integer := 0;
    new_category text := trim(p_category);
BEGIN
    IF coalesce(cardinality(p_codes),0)>200 OR EXISTS (
        SELECT 1 FROM unnest(p_codes) AS c(code)
        WHERE code IS NULL OR length(code) NOT BETWEEN 1 AND 128 OR code ~ '[[:space:][:cntrl:]]'
    ) THEN RETURN '{"error":"每次最多录入 200 个兑换码。每行一个，每个最多 128 字符。"}'; END IF;
    IF cardinality(p_codes)>0 AND new_category<>'兑换券' THEN
        RETURN '{"error":"只有兑换券类型可以录入兑换码。"}';
    END IF;
    IF p_id IS NULL THEN
        INSERT INTO wzq_private.prizes(name, category, description, cost, stock, active)
            VALUES (trim(p_name),new_category,p_description,p_cost,
                    CASE WHEN new_category<>'兑换券' THEN p_stock END,p_active) RETURNING id INTO saved_prize;
    ELSE
        PERFORM 1 FROM wzq_private.prizes WHERE id=p_id AND version=p_version FOR UPDATE;
        IF NOT FOUND THEN RETURN '{"error":"奖品已发生变化，请刷新后重新编辑。"}'; END IF;
        IF new_category<>'兑换券' AND (
            EXISTS (SELECT 1 FROM wzq_private.reward_codes c WHERE c.prize_id=p_id AND c.redemption_id IS NULL)
            OR EXISTS (SELECT 1 FROM wzq_private.redemptions r
                       WHERE r.prize_id=p_id AND r.category='兑换券' AND r.fulfilled_at IS NULL)
        ) THEN RETURN '{"error":"还有兑换码库存或待发放订单，请保留兑换券类型。"}'; END IF;
        UPDATE wzq_private.prizes SET name=trim(p_name), category=new_category, description=p_description,
            stock=CASE WHEN new_category<>'兑换券' THEN p_stock END, cost=p_cost, active=p_active,
            version=version+1 WHERE id=p_id;
    END IF;
    IF cardinality(p_codes)>0 THEN
        INSERT INTO wzq_private.reward_codes(code, prize_id)
            SELECT code, saved_prize FROM unnest(p_codes) AS c(code) ORDER BY code ON CONFLICT (code) DO NOTHING;
        GET DIAGNOSTICS imported = ROW_COUNT;

        -- Give existing paid orders priority over new redemptions.
        WITH waiting AS (
            SELECT r.id,row_number() OVER (ORDER BY r.id) AS position FROM wzq_private.redemptions r
            WHERE r.prize_id=saved_prize AND r.category='兑换券' AND r.fulfilled_at IS NULL
        ), available_codes AS (
            SELECT c.code,row_number() OVER (ORDER BY c.code) AS position FROM wzq_private.reward_codes c
            WHERE c.prize_id=saved_prize AND c.redemption_id IS NULL
        ), assigned AS (
            UPDATE wzq_private.reward_codes c SET redemption_id=w.id
            FROM waiting w JOIN available_codes a USING (position) WHERE c.code=a.code RETURNING c.redemption_id
        )
        UPDATE wzq_private.redemptions r SET fulfilled_at=now() FROM assigned a WHERE r.id=a.redemption_id;
    END IF;
    RETURN jsonb_build_object('ok',true,'imported',imported);
END $$;
CREATE OR REPLACE FUNCTION wzq_api.save_prize(p_id integer, p_version bigint, p_name text, p_category text,
    p_description text, p_cost integer, p_stock integer, p_active boolean) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path=pg_catalog AS $$
    SELECT wzq_api.save_prize_with_codes(p_id,p_version,p_name,p_category,p_description,p_cost,p_stock,p_active,NULL)
$$;
CREATE OR REPLACE FUNCTION wzq_api.redeem_prize(p_user bigint, p_request uuid, p_prize integer, p_cost integer)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE
    prize wzq_private.prizes;
    receipt wzq_private.redemptions;
    available bigint;
    voucher_code text;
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
    IF prize.category='兑换券' THEN
        -- The prize row lock serializes allocation and imports for this prize.
        SELECT code INTO voucher_code FROM wzq_private.reward_codes
        WHERE prize_id=p_prize AND redemption_id IS NULL ORDER BY code LIMIT 1;
        IF NOT FOUND THEN RETURN '{"error":"兑换码已领完，请等待补充。"}'; END IF;
    ELSIF prize.stock=0 THEN RETURN '{"error":"奖品已兑完。"}';
    END IF;
    IF available<prize.cost THEN RETURN '{"error":"可用积分不足。"}'; END IF;
    UPDATE wzq_private.wallets SET balance=balance-prize.cost WHERE user_id=p_user;
    INSERT INTO wzq_private.redemptions(user_id,request_id,prize_id,name,category,cost,fulfilled_at)
        VALUES(p_user,p_request,prize.id,prize.name,prize.category,prize.cost,
               CASE WHEN voucher_code IS NOT NULL THEN now() END) RETURNING * INTO receipt;
    IF voucher_code IS NOT NULL THEN
        UPDATE wzq_private.reward_codes SET redemption_id=receipt.id WHERE code=voucher_code;
    ELSIF prize.stock IS NOT NULL THEN
        UPDATE wzq_private.prizes SET stock=stock-1, version=version+1 WHERE id=p_prize;
    END IF;
    RETURN jsonb_build_object('id',receipt.id);
END $$;
CREATE OR REPLACE FUNCTION wzq_api.fulfill_reward(p_id bigint) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
BEGIN
    UPDATE wzq_private.redemptions SET fulfilled_at=coalesce(fulfilled_at,now()) WHERE id=p_id AND category<>'兑换券';
    IF NOT FOUND THEN RETURN '{"error":"找不到可手动发放的订单。兑换券请在奖品设置中录入兑换码。"}'; END IF;
    RETURN '{"ok":true}';
END $$;

REVOKE ALL ON FUNCTION wzq_api.save_scored_events(jsonb), wzq_api.prize_catalog(bigint,boolean),
    wzq_api.reward_orders(bigint,bigint), wzq_api.save_prize(integer,bigint,text,text,text,integer,integer,boolean),
    wzq_api.save_prize_with_codes(integer,bigint,text,text,text,integer,integer,boolean,text[]),
    wzq_api.redeem_prize(bigint,uuid,integer,integer), wzq_api.fulfill_reward(bigint),
    wzq_api.game_point_rules(), wzq_api.save_game_point_rule(text,integer), wzq_api.point_users(text,bigint),
    wzq_api.point_adjustments(bigint), wzq_api.adjust_points(bigint,bigint,uuid,integer,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION wzq_api.save_scored_events(jsonb), wzq_api.prize_catalog(bigint,boolean),
    wzq_api.reward_orders(bigint,bigint), wzq_api.save_prize(integer,bigint,text,text,text,integer,integer,boolean),
    wzq_api.save_prize_with_codes(integer,bigint,text,text,text,integer,integer,boolean,text[]),
    wzq_api.redeem_prize(bigint,uuid,integer,integer), wzq_api.fulfill_reward(bigint),
    wzq_api.game_point_rules(), wzq_api.save_game_point_rule(text,integer), wzq_api.point_users(text,bigint),
    wzq_api.point_adjustments(bigint), wzq_api.adjust_points(bigint,bigint,uuid,integer,text) TO wzq_app;
NOTIFY pgrst, 'reload schema';
COMMIT;
