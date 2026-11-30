-- Run after the rewards and fair-play migrations in a test database.
BEGIN;
DO $$
DECLARE
    uid bigint := 9007199254740201;
    players jsonb := jsonb_build_array(jsonb_build_object('id',uid,'name','初始昵称'),
        jsonb_build_object('id',uid+1,'name','对手'),jsonb_build_object('id',uid+2,'name','第三位玩家'));
    req uuid := gen_random_uuid();
    configured_at bigint;
    events jsonb;
    review jsonb;
    adjustment jsonb;
BEGIN
    ASSERT wzq_api.game_point_rules()='{"gomoku":1,"go":10,"xiangqi":10,"junqi":1,"ddz":1}'::jsonb;
    ASSERT wzq_api.save_game_point_rule('missing',10) ? 'error';
    ASSERT wzq_api.save_game_point_rule('go',-1) ? 'error';
    PERFORM wzq_api.save_game_point_rule('gomoku',3);
    PERFORM wzq_api.save_game_point_rule('xiangqi',12);
    PERFORM wzq_api.save_game_point_rule('junqi',0);
    PERFORM wzq_api.save_game_point_rule('ddz',5);
    PERFORM wzq_api.save_game_point_rule('go',30);
    SELECT max(effective_at) INTO configured_at FROM wzq_private.game_point_rules;

    SELECT jsonb_agg(jsonb_build_object(
        'match',jsonb_build_object('id',md5(random()::text),'game',game,'start',finished-100000,
            'instance','test','players','[]'::jsonb),
        'seq',1,'at',finished,'status','finished','action','测试结算',
        'rankedPlayers',CASE WHEN game<>'ddz' THEN players-2
            WHEN detail->>'landlord'='0' THEN jsonb_build_array(players->0,players->2,jsonb_build_object('id',uid+4,'name','牌友'))
            ELSE jsonb_build_array(players->0,jsonb_build_object('id',uid+4,'name','牌友'),players->2) END,
        'detail',detail)) INTO events FROM (VALUES
        ('gomoku',configured_at,'{"winner":1}'::jsonb),
        ('go',configured_at-1000,'{"winner":1}'),
        ('go',configured_at,'{"winner":1}'),
        ('xiangqi',configured_at,'{"winner":1}'),
        ('junqi',configured_at,'{"winner":1}'),
        ('ddz',configured_at,'{"landlord":0,"winnerSeat":0,"deltas":[8,0,0]}'),
        ('ddz',configured_at,'{"landlord":1,"winnerSeat":0,"deltas":[3,0,4]}')
    ) matches(game,finished,detail);
    PERFORM wzq_api.save_scored_events(events || jsonb_build_array(
        jsonb_build_object('account',jsonb_build_object('id',uid,'name','新版昵称'),'at',configured_at),
        jsonb_build_object('account',jsonb_build_object('id',uid,'name','过期昵称'),'at',configured_at-1),
        jsonb_build_object('account',jsonb_build_object('id',uid+3,'name','尚未对战'),'at',configured_at)));
    PERFORM wzq_api.save_scored_events(events);
    ASSERT (SELECT balance FROM wzq_private.wallets WHERE user_id=uid)=110;
    ASSERT (SELECT balance FROM wzq_private.wallets WHERE user_id=uid+1)=0;
    ASSERT (SELECT balance FROM wzq_private.wallets WHERE user_id=uid+2)=20;
    ASSERT wzq_api.point_users('新版',NULL)->0->>'id'=uid::text;
    ASSERT wzq_api.point_users('过期昵称',NULL)='[]'::jsonb;
    ASSERT wzq_api.point_users((uid+3)::text,uid+2)->0->>'balance'='0';
    ASSERT wzq_api.point_users((uid+3)::text,uid+3)='[]'::jsonb;

    review := jsonb_build_object('match',jsonb_build_object('id',md5(random()::text),'game','go',
        'start',configured_at-1000,'instance','test','players','[]'::jsonb),
        'seq',1,'at',configured_at,'status','finished','action','测试复核',
        'rankedPlayers',jsonb_build_array(players->0,players->2),'detail','{"winner":1,"reason":"resign"}'::jsonb);
    PERFORM wzq_api.save_scored_events(jsonb_build_array(review));
    ASSERT (SELECT balance FROM wzq_private.wallets WHERE user_id=uid)=110;
    PERFORM pg_sleep(0.005);
    PERFORM wzq_api.save_game_point_rule('go',99);
    ASSERT wzq_api.game_point_rules()->>'go'='99';
    PERFORM wzq_api.review_score(review->'match'->>'id',1,true);
    ASSERT (SELECT balance FROM wzq_private.wallets WHERE user_id=uid)=140;

    adjustment := wzq_api.adjust_points(uid+3,1,req,25,'活动奖励');
    ASSERT adjustment->>'balance'='25';
    ASSERT wzq_api.adjust_points(uid+3,1,req,25,'活动奖励')=adjustment;
    ASSERT wzq_api.adjust_points(uid+3,1,req,26,'活动奖励') ? 'error';
    ASSERT wzq_api.adjust_points(uid+3,1,gen_random_uuid(),-26,'误发扣回') ? 'error';
    ASSERT wzq_api.adjust_points(uid+3,1,gen_random_uuid(),0,'误发扣回') ? 'error';
    ASSERT wzq_api.adjust_points(uid+3,1,gen_random_uuid(),-5,'误发扣回')->>'balance'='20';
    ASSERT wzq_api.prize_catalog(uid+3,false)->>'balance'='20';
    ASSERT jsonb_array_length(wzq_api.point_adjustments(uid+3))=2;
    ASSERT wzq_api.point_adjustments(uid+3)->0->>'reason'='误发扣回';
    ASSERT wzq_api.daily_leaderboard(uid+3)->'you'='null'::jsonb;
END $$;
ROLLBACK;
