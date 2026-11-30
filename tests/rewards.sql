-- Run against a migrated test database with psql -v ON_ERROR_STOP=1.
BEGIN;
DO $$
DECLARE
    uid bigint := 9007199254740011;
    players jsonb := jsonb_build_array(jsonb_build_object('id',uid,'name','测试玩家'),null);
    ts bigint := extract(epoch FROM now())::bigint;
    events jsonb; prize integer; receipt jsonb; ranking jsonb; losing_rank jsonb;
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
        CASE game WHEN 'ddz' THEN jsonb_build_array(players->0,jsonb_build_object('id',uid+1,'name','黑棋'),
            jsonb_build_object('id',uid+2,'name','第三位玩家'))
            WHEN 'go' THEN jsonb_build_array(jsonb_build_object('id',uid+1,'name','黑棋'),players->0)
            ELSE jsonb_build_array(players->0,jsonb_build_object('id',uid+1,'name','黑棋')) END,
        'detail',CASE WHEN game='ddz' THEN '{"landlord":0,"winnerSeat":0,"deltas":[4,-2,-2]}'::jsonb
                     WHEN game='go' THEN '{"winner":2}'::jsonb
                     ELSE '{"winner":1}'::jsonb END))
    INTO events FROM unnest(ARRAY['gomoku','go','xiangqi','junqi','ddz']) AS g(game);
    PERFORM wzq_api.save_scored_events(jsonb_path_query_array(events, '$[*] ? (@.match.game == "go")'));
    ASSERT wzq_api.daily_leaderboard(uid)->'you'->>'points'='10';
    ASSERT (SELECT balance FROM wzq_private.wallets WHERE user_id=uid)=11;
    ASSERT wzq_api.daily_leaderboard(uid+1)->'you'->>'points'='0';
    ASSERT (SELECT balance FROM wzq_private.wallets WHERE user_id=uid+1)=0;
    PERFORM wzq_api.save_scored_events(events);
    PERFORM wzq_api.save_scored_events(events);
    ranking := wzq_api.daily_leaderboard(uid)->'you';
    ASSERT ranking->>'points'='26' AND ranking->>'wins'='5';
    ASSERT (SELECT balance FROM wzq_private.wallets WHERE user_id=uid)=27;
    losing_rank := wzq_api.daily_leaderboard(uid+1)->'you';
    ASSERT losing_rank->>'points'='0' AND losing_rank->>'losses'='5' AND losing_rank->>'games'='5';
    ASSERT (SELECT balance FROM wzq_private.wallets WHERE user_id=uid+1)=0;
    ASSERT (SELECT count(*) FROM wzq_private.game_events WHERE match_id IN (
        SELECT e->'match'->>'id' FROM jsonb_array_elements(events) AS e
    ) AND (detail ? 'winner' OR detail ? 'winnerSeat'))=5;

    PERFORM wzq_api.save_prize(NULL,NULL,'奖品','测试类型','',3,2,true);
    SELECT currval(pg_get_serial_sequence('wzq_private.prizes','id')) INTO prize;
    ASSERT wzq_api.redeem_prize(uid,req,prize,2) ? 'error';
    receipt := wzq_api.redeem_prize(uid,req,prize,3);
    ASSERT receipt ? 'id' AND receipt=wzq_api.redeem_prize(uid,req,prize,3);
    ASSERT (SELECT stock FROM wzq_private.prizes WHERE id=prize)=1;
    ASSERT (SELECT balance FROM wzq_private.wallets WHERE user_id=uid)=24;
    ASSERT wzq_api.daily_leaderboard(uid)->'you'=ranking;
    ASSERT wzq_api.save_prize(prize,1,'旧库存','测试类型','',3,2,true) ? 'error';
    PERFORM wzq_api.save_prize(prize,2,'新名称','新类型','',25,1,true);
    ASSERT wzq_api.redeem_prize(uid,gen_random_uuid(),prize,25) ? 'error';
    PERFORM wzq_api.fulfill_reward((receipt->>'id')::bigint);
    ASSERT EXISTS (SELECT 1 FROM wzq_private.redemptions WHERE id=(receipt->>'id')::bigint
        AND name='奖品' AND category='测试类型' AND cost=3 AND fulfilled_at IS NOT NULL);
END $$;

DO $$
DECLARE
    first_user bigint := 9007199254740101;
    second_user bigint := first_user + 1;
    third_user bigint := first_user + 2;
    prize integer;
    request uuid := gen_random_uuid();
    receipt jsonb;
    code_a text := gen_random_uuid()::text;
    code_b text := gen_random_uuid()::text;
BEGIN
    INSERT INTO wzq_private.wallets VALUES (first_user,100),(second_user,100),(third_user,100);
    INSERT INTO wzq_private.prizes(name,category,description,cost,stock,active)
        VALUES ('测试兑换券','兑换券','',100,10,true) RETURNING id INTO prize;
    ASSERT (SELECT p->>'stock' FROM jsonb_array_elements(wzq_api.prize_catalog(NULL,false)->'prizes') p
        WHERE (p->>'id')::int=prize)='0';
    ASSERT wzq_api.redeem_prize(third_user,gen_random_uuid(),prize,100) ? 'error';
    ASSERT (SELECT balance FROM wzq_private.wallets WHERE user_id=third_user)=100;

    -- Simulate a paid order from before codes were supported.
    INSERT INTO wzq_private.redemptions(user_id,request_id,prize_id,name,category,cost)
        VALUES(first_user,gen_random_uuid(),prize,'测试兑换券','兑换券',100);
    UPDATE wzq_private.wallets SET balance=0 WHERE user_id=first_user;
    ASSERT wzq_api.save_prize_with_codes(prize,1,'测试兑换券','兑换券','',100,NULL,true,
        ARRAY[code_a,code_a,code_b])->>'imported'='2';
    ASSERT wzq_api.reward_orders(first_user,NULL)->0->>'code'=least(code_a,code_b);
    ASSERT (wzq_api.reward_orders(first_user,NULL)->0->>'fulfilled_at') IS NOT NULL;
    ASSERT (SELECT balance FROM wzq_private.wallets WHERE user_id=first_user)=0;
    ASSERT wzq_api.prize_catalog(NULL,false)::text NOT LIKE '%' || code_b || '%';
    ASSERT wzq_api.prize_catalog(NULL,true)::text NOT LIKE '%' || code_a || '%';
    ASSERT (SELECT p->>'stock' FROM jsonb_array_elements(wzq_api.prize_catalog(NULL,false)->'prizes') p
        WHERE (p->>'id')::int=prize)='1';

    receipt := wzq_api.redeem_prize(second_user,request,prize,100);
    ASSERT receipt ? 'id' AND receipt=wzq_api.redeem_prize(second_user,request,prize,100);
    ASSERT wzq_api.reward_orders(second_user,NULL)->0->>'code'=greatest(code_a,code_b);
    ASSERT wzq_api.reward_orders(third_user,NULL)='[]'::jsonb;
    ASSERT wzq_api.reward_orders(NULL,NULL)::text NOT LIKE '%"code"%';
    ASSERT wzq_api.redeem_prize(third_user,gen_random_uuid(),prize,100) ? 'error';
    ASSERT (SELECT balance FROM wzq_private.wallets WHERE user_id=third_user)=100;
END $$;
ROLLBACK;
