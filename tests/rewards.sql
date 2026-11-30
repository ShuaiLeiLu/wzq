-- Run against a migrated test database with psql -v ON_ERROR_STOP=1.
BEGIN;
DO $$
DECLARE
    uid bigint := 9007199254740011;
    players jsonb := jsonb_build_array(jsonb_build_object('id',uid,'name','测试玩家'),null);
    ts bigint := extract(epoch FROM now())::bigint;
    events jsonb; prize integer; receipt jsonb; ranking jsonb;
    req uuid := gen_random_uuid();
BEGIN
    -- A score immediately before today's Shanghai midnight only belongs to yesterday.
    PERFORM wzq_api.record_ranked_match(md5(random()::text),
        extract(epoch FROM ((now() AT TIME ZONE 'Asia/Shanghai')::date::timestamp AT TIME ZONE 'Asia/Shanghai'))::bigint-1,
        1,players);
    ASSERT wzq_api.daily_leaderboard(uid)->'you'='null'::jsonb;
    SELECT jsonb_agg(jsonb_build_object(
        'match',jsonb_build_object('id',md5(random()::text),'game',game,'start',ts*1000,'instance','test','players','[]'::jsonb),
        'seq',1,'at',ts*1000,'status','finished','action','测试结算','rankedPlayers',
        CASE game WHEN 'ddz' THEN players || '[null]'::jsonb
            WHEN 'go' THEN jsonb_build_array(jsonb_build_object('id',uid+1,'name','黑棋'),players->0)
            ELSE players END,
        'detail',CASE WHEN game='ddz' THEN '{"landlord":0,"winnerSeat":0,"deltas":[4,-2,-2]}'::jsonb
                     WHEN game='go' THEN '{"winner":2}'::jsonb
                     ELSE '{"winner":1}'::jsonb END))
    INTO events FROM unnest(ARRAY['gomoku','go','ddz']) AS g(game);
    PERFORM wzq_api.save_scored_events(jsonb_path_query_array(events, '$[*] ? (@.match.game == "go")'));
    ASSERT wzq_api.daily_leaderboard(uid)->'you'->>'points'='10';
    ASSERT (SELECT balance FROM wzq_private.wallets WHERE user_id=uid)=11;
    ASSERT wzq_api.daily_leaderboard(uid+1)->'you'->>'points'='-1';
    ASSERT (SELECT balance FROM wzq_private.wallets WHERE user_id=uid+1)=-1;
    PERFORM wzq_api.save_scored_events(events);
    PERFORM wzq_api.save_scored_events(events);
    ranking := wzq_api.daily_leaderboard(uid)->'you';
    ASSERT ranking->>'points'='15' AND ranking->>'wins'='3';
    ASSERT (SELECT balance FROM wzq_private.wallets WHERE user_id=uid)=16;

    PERFORM wzq_api.save_prize(NULL,NULL,'奖品','测试类型','',3,2,true);
    SELECT currval(pg_get_serial_sequence('wzq_private.prizes','id')) INTO prize;
    ASSERT wzq_api.redeem_prize(uid,req,prize,2) ? 'error';
    receipt := wzq_api.redeem_prize(uid,req,prize,3);
    ASSERT receipt ? 'id' AND receipt=wzq_api.redeem_prize(uid,req,prize,3);
    ASSERT (SELECT stock FROM wzq_private.prizes WHERE id=prize)=1;
    ASSERT (SELECT balance FROM wzq_private.wallets WHERE user_id=uid)=13;
    ASSERT wzq_api.daily_leaderboard(uid)->'you'=ranking;
    ASSERT wzq_api.save_prize(prize,1,'旧库存','测试类型','',3,2,true) ? 'error';
    PERFORM wzq_api.save_prize(prize,2,'新名称','新类型','',14,1,true);
    ASSERT wzq_api.redeem_prize(uid,gen_random_uuid(),prize,14) ? 'error';
    PERFORM wzq_api.fulfill_reward((receipt->>'id')::bigint);
    ASSERT EXISTS (SELECT 1 FROM wzq_private.redemptions WHERE id=(receipt->>'id')::bigint
        AND name='奖品' AND category='测试类型' AND cost=3 AND fulfilled_at IS NOT NULL);
END $$;
ROLLBACK;
