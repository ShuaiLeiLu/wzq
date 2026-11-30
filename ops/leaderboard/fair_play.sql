-- Apply after rewards.sql on new and existing databases.
BEGIN;

CREATE TABLE IF NOT EXISTS wzq_private.score_checks (
    match_id text PRIMARY KEY REFERENCES wzq_private.game_history(id),
    finished_at bigint NOT NULL,
    players jsonb NOT NULL,
    board_winner integer,
    winners bigint[] NOT NULL,
    losers bigint[] NOT NULL,
    reasons text[] NOT NULL,
    approved boolean,
    reviewed_by bigint,
    reviewed_at timestamptz
);
ALTER TABLE wzq_private.score_checks ADD COLUMN IF NOT EXISTS evidence jsonb;
CREATE INDEX IF NOT EXISTS score_checks_finished ON wzq_private.score_checks(finished_at);
CREATE INDEX IF NOT EXISTS score_checks_review ON wzq_private.score_checks((approved IS NOT NULL), finished_at)
    WHERE cardinality(reasons) > 0;

CREATE OR REPLACE FUNCTION wzq_private.credit_checked_match(p_id text) RETURNS void
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
    score wzq_private.score_checks%ROWTYPE;
    game text;
BEGIN
    SELECT * INTO STRICT score FROM wzq_private.score_checks WHERE match_id=p_id;
    SELECT h.game INTO STRICT game FROM wzq_private.game_history h WHERE h.id=p_id;
    IF game='ddz' THEN
        PERFORM wzq_private.record_ddz_match(p_id, score.finished_at/1000, score.players,
            wzq_private.game_win_points('ddz',score.finished_at));
    ELSE
        PERFORM wzq_private.record_board_match(p_id, score.finished_at, score.board_winner, score.players, game);
    END IF;
END $$;

CREATE OR REPLACE FUNCTION wzq_api.save_scored_events(p_events jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE
    e jsonb;
    v_id text;
    game text;
    finished bigint;
    seconds_played bigint;
    board_winner integer;
    landlord integer;
    winning_seat integer;
    players jsonb;
    winners bigint[];
    losers bigint[];
    duplicate_account boolean;
    reasons text[];
    repeat_pairs jsonb;
    win_bursts jsonb;
BEGIN
    -- Serialize scoring and reviews so concurrent batches see the same prior settlements.
    PERFORM pg_advisory_xact_lock(hashtext('wzq.score_checks'));
    PERFORM wzq_private.save_history_batch(p_events);
    FOR e IN SELECT value FROM jsonb_array_elements(p_events)
        WHERE value->>'status'='finished' AND value ? 'rankedPlayers'
        ORDER BY (value->>'at')::bigint LOOP
        v_id := e->'match'->>'id';
        game := e->'match'->>'game';
        IF EXISTS (SELECT FROM wzq_private.score_checks s WHERE s.match_id=v_id)
            OR EXISTS (SELECT FROM wzq_private.ranked_matches r WHERE r.id=v_id)
            OR EXISTS (SELECT FROM wzq_private.ddz_matches d WHERE d.id=v_id) THEN
            CONTINUE;
        END IF;
        IF EXISTS (SELECT FROM jsonb_array_elements(e->'rankedPlayers') p WHERE p->>'id' IS NULL) THEN
            CONTINUE;
        END IF;

        finished := (e->>'at')::bigint;
        seconds_played := (finished - (e->'match'->>'start')::bigint)/1000;
        board_winner := (e->'detail'->>'winner')::integer;
        landlord := (e->'detail'->>'landlord')::integer;
        winning_seat := (e->'detail'->>'winnerSeat')::integer;
        IF game<>'ddz' AND board_winner IS NULL THEN CONTINUE; END IF;

        SELECT jsonb_agg(player || jsonb_build_object('won', won, 'delta', e->'detail'->'deltas'->(seat::int-1)) ORDER BY seat),
            array_agg(id) FILTER (WHERE won), array_agg(id) FILTER (WHERE NOT won), count(*)<>count(DISTINCT id)
        INTO players, winners, losers, duplicate_account
        FROM (
            SELECT player, seat, (player->>'id')::bigint AS id,
                CASE WHEN game='ddz' THEN (seat-1=landlord)=(winning_seat=landlord) ELSE seat=board_winner END AS won
            FROM jsonb_array_elements(e->'rankedPlayers') WITH ORDINALITY AS p(player,seat)
        ) seats;
        IF winners IS NULL OR losers IS NULL THEN CONTINUE; END IF;

        reasons := ARRAY[]::text[];
        repeat_pairs := NULL;
        win_bursts := NULL;
        IF duplicate_account THEN
            reasons := ARRAY['duplicate_account'];
        ELSE
            IF seconds_played<90 AND e->'detail'->>'reason' IN ('resign','left','timeout') THEN
                reasons := array_append(reasons,'early_finish');
            END IF;
            IF game='go' AND e->'detail'->>'reason'='score'
                AND coalesce((e->'detail'->>'placements')::integer < 8, seconds_played<90) THEN
                reasons := array_append(reasons,'few_go_moves');
            END IF;
            -- An outbox batch can arrive late. Include games finished on either side of this one.
            SELECT jsonb_agg(jsonb_build_object('winner',winner::text,'opponent',opponent::text,'matches',matches)
                ORDER BY winner,opponent) INTO repeat_pairs FROM (
                SELECT w AS winner, l AS opponent, count(*)+1 AS matches
                FROM unnest(winners) w CROSS JOIN unnest(losers) l
                JOIN wzq_private.score_checks s ON s.winners @> ARRAY[w] AND s.losers @> ARRAY[l]
                WHERE s.finished_at BETWEEN finished-86400000 AND finished+86400000
                    AND s.approved IS DISTINCT FROM false
                GROUP BY w,l HAVING count(*)>=5
            ) pairs;
            IF repeat_pairs IS NOT NULL THEN
                reasons := array_append(reasons,'repeat_opponent');
            END IF;
            SELECT jsonb_agg(jsonb_build_object('winner',winner::text,'matches',matches)
                ORDER BY winner) INTO win_bursts FROM (
                SELECT w AS winner, count(*)+1 AS matches
                FROM unnest(winners) w JOIN wzq_private.score_checks s ON s.winners @> ARRAY[w]
                WHERE s.finished_at BETWEEN finished-1800000 AND finished+1800000
                    AND s.approved IS DISTINCT FROM false
                GROUP BY w HAVING count(*)>=12
            ) bursts;
            IF win_bursts IS NOT NULL THEN
                reasons := array_append(reasons,'many_wins');
            END IF;
        END IF;

        INSERT INTO wzq_private.score_checks (match_id,finished_at,players,board_winner,winners,losers,reasons,evidence,approved)
        VALUES (v_id,finished,players,board_winner,winners,losers,reasons,
            CASE WHEN repeat_pairs IS NOT NULL OR win_bursts IS NOT NULL THEN
                jsonb_build_object('repeatPairs',repeat_pairs,'winBursts',win_bursts) END,
            CASE WHEN duplicate_account THEN false WHEN cardinality(reasons)=0 THEN true END);
        IF cardinality(reasons)=0 THEN PERFORM wzq_private.credit_checked_match(v_id); END IF;
    END LOOP;
END $$;

CREATE OR REPLACE FUNCTION wzq_api.score_reviews() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
    SELECT coalesce(jsonb_agg(jsonb_build_object(
        'id', s.match_id, 'game', h.game, 'room', h.room, 'finishedAt', s.finished_at,
        'seconds', greatest(0,(s.finished_at-h.started)/1000), 'players', (
            SELECT jsonb_agg(jsonb_build_object('id', player->>'id', 'name', player->>'name', 'won', player->'won') ORDER BY seat)
            FROM jsonb_array_elements(s.players) WITH ORDINALITY AS p(player,seat)
        ), 'reasons', s.reasons, 'evidence', s.evidence, 'approved', s.approved
    ) ORDER BY s.approved IS NOT NULL, s.finished_at DESC, s.match_id), '[]'::jsonb)
    FROM (
        (SELECT * FROM wzq_private.score_checks WHERE cardinality(reasons)>0 AND approved IS NULL
            ORDER BY finished_at, match_id LIMIT 25)
        UNION ALL
        (SELECT * FROM wzq_private.score_checks WHERE cardinality(reasons)>0 AND approved IS NOT NULL
            ORDER BY finished_at DESC, match_id LIMIT 25)
    ) s JOIN wzq_private.game_history h ON h.id=s.match_id;
$$;

CREATE OR REPLACE FUNCTION wzq_api.review_score(p_id text, p_admin bigint, p_approve boolean) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('wzq.score_checks'));
    UPDATE wzq_private.score_checks
    SET approved=p_approve, reviewed_by=p_admin, reviewed_at=statement_timestamp()
    WHERE match_id=p_id AND approved IS NULL AND p_admin IS NOT NULL AND p_approve IS NOT NULL;
    IF FOUND THEN
        IF p_approve THEN PERFORM wzq_private.credit_checked_match(p_id); END IF;
    ELSIF NOT EXISTS (SELECT FROM wzq_private.score_checks WHERE match_id=p_id
        AND reviewed_by IS NOT NULL AND approved=p_approve) THEN
        RETURN jsonb_build_object('error','这局积分已处理或无法复核。');
    END IF;
    RETURN jsonb_build_object('approved',p_approve);
END $$;

-- Current servers submit only through save_scored_events.
REVOKE EXECUTE ON FUNCTION wzq_api.record_ranked_match(text,bigint,integer,jsonb),
    wzq_api.record_ddz_match(text,bigint,jsonb) FROM wzq_app;
REVOKE ALL ON FUNCTION wzq_api.score_reviews(), wzq_api.review_score(text,bigint,boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION wzq_api.score_reviews(), wzq_api.review_score(text,bigint,boolean) TO wzq_app;
NOTIFY pgrst, 'reload schema';
COMMIT;
