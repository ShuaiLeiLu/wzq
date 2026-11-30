-- Run against a migrated test database with psql -v ON_ERROR_STOP=1.
BEGIN;

CREATE FUNCTION pg_temp.finish_match(p_key text, p_game text, p_finish bigint, p_seconds integer,
    p_ids bigint[], p_detail jsonb) RETURNS jsonb LANGUAGE sql AS $$
    SELECT jsonb_build_object(
        'match', jsonb_build_object('id',md5(p_key), 'game',p_game, 'room','4321',
            'start',p_finish-p_seconds*1000, 'instance','test', 'players',jsonb_build_array('A','B','C')),
        'seq',1, 'at',p_finish, 'status','finished', 'action','测试结算', 'detail',p_detail,
        'rankedPlayers', (SELECT jsonb_agg(CASE WHEN id IS NOT NULL THEN
            jsonb_build_object('id',id,'name','棋手 ' || id) END ORDER BY seat)
            FROM unnest(p_ids) WITH ORDINALITY AS p(id,seat))
    );
$$;

DO $$
DECLARE
    a bigint := 9007199254740201;
    b bigint := a+1;
    c bigint := a+2;
    admin bigint := a+10;
    ts bigint := floor(extract(epoch FROM now())*1000);
    repeated jsonb;
BEGIN
    ASSERT NOT has_function_privilege('wzq_app','wzq_api.record_ranked_match(text,bigint,integer,jsonb)','EXECUTE');
    ASSERT NOT has_function_privilege('wzq_app','wzq_api.record_ddz_match(text,bigint,jsonb)','EXECUTE');
    PERFORM wzq_api.save_scored_events(jsonb_build_array(
        jsonb_build_object('account',jsonb_build_object('id',a,'name','登录用户'),'at',ts),
        pg_temp.finish_match('guest','gomoku',ts,200,ARRAY[a,NULL],'{"winner":1,"reason":"line"}'),
        pg_temp.finish_match('duplicate','junqi',ts,200,ARRAY[a,a],'{"winner":1,"reason":"flag"}'),
        pg_temp.finish_match('early','xiangqi',ts,5,ARRAY[a,b],'{"winner":1,"reason":"resign"}'),
        pg_temp.finish_match('go-score','go',ts,200,ARRAY[a,c],'{"winner":1,"reason":"score","placements":0}')
    ));
    ASSERT (SELECT balance FROM wzq_private.wallets WHERE user_id=a)=0;
    ASSERT (SELECT name FROM wzq_private.wallets WHERE user_id=a)='登录用户';
    ASSERT wzq_api.daily_leaderboard(a)->'you'='null'::jsonb;
    ASSERT (SELECT status FROM wzq_private.game_history WHERE id=md5('guest'))='finished';
    ASSERT NOT EXISTS (SELECT FROM wzq_private.score_checks WHERE match_id=md5('guest'));
    ASSERT EXISTS (SELECT FROM wzq_private.score_checks
        WHERE match_id=md5('duplicate') AND reasons=ARRAY['duplicate_account'] AND approved=false);
    ASSERT EXISTS (SELECT FROM wzq_private.score_checks
        WHERE match_id=md5('early') AND reasons=ARRAY['early_finish'] AND approved IS NULL);
    ASSERT EXISTS (SELECT FROM wzq_private.score_checks
        WHERE match_id=md5('go-score') AND reasons=ARRAY['few_go_moves'] AND approved IS NULL);
    ASSERT wzq_api.review_score(md5('duplicate'),admin,true) ? 'error';
    ASSERT wzq_api.review_score(md5('early'),admin,false)->>'approved'='false';
    ASSERT wzq_api.review_score(md5('early'),admin,true) ? 'error';

    PERFORM wzq_api.save_scored_events((SELECT jsonb_agg(pg_temp.finish_match('normal'||i,'gomoku',
        ts-i*1000,200,ARRAY[a,b],'{"winner":1,"reason":"line"}')) FROM generate_series(1,5) AS g(i)));
    -- The farmers both win. One has repeatedly beaten this landlord in another game.
    repeated := jsonb_build_array(pg_temp.finish_match('repeat','ddz',ts,180,ARRAY[a,b,c],
        '{"landlord":1,"winnerSeat":2,"deltas":[2,-4,2]}'));
    PERFORM wzq_api.save_scored_events(repeated);
    PERFORM wzq_api.save_scored_events(repeated);
    ASSERT (SELECT balance FROM wzq_private.wallets WHERE user_id=a)=5;
    ASSERT NOT EXISTS (SELECT FROM wzq_private.wallets WHERE user_id=c);
    ASSERT EXISTS (SELECT FROM jsonb_array_elements(wzq_api.score_reviews()) review
        WHERE review->>'id'=md5('repeat') AND review->'reasons'='["repeat_opponent"]'::jsonb
        AND review->'approved'='null'::jsonb AND review->'players'->0->>'id'=a::text
        AND review->'evidence'->'repeatPairs'=jsonb_build_array(jsonb_build_object('winner',a::text,'opponent',b::text,'matches',6)));
    ASSERT wzq_api.review_score(md5('repeat'),admin,true)->>'approved'='true';
    ASSERT wzq_api.review_score(md5('repeat'),admin,true)->>'approved'='true';
    PERFORM wzq_api.save_scored_events(repeated);
    ASSERT (SELECT balance FROM wzq_private.wallets WHERE user_id=a)=7;
    ASSERT (SELECT balance FROM wzq_private.wallets WHERE user_id=c)=2;
    ASSERT (SELECT points FROM wzq_private.ddz_daily_scores WHERE user_id=a)=2;
    ASSERT (SELECT reviewed_by FROM wzq_private.score_checks WHERE match_id=md5('repeat'))=admin;

    -- Changing opponents cannot reset the rolling win-rate signal.
    PERFORM wzq_api.save_scored_events((SELECT jsonb_agg(pg_temp.finish_match('volume'||i,'junqi',
        ts+i*1000,200,ARRAY[a+100,a+100+i],'{"winner":1,"reason":"flag"}')) FROM generate_series(1,13) AS g(i)));
    ASSERT (SELECT balance FROM wzq_private.wallets WHERE user_id=a+100)=12;
    ASSERT EXISTS (SELECT FROM wzq_private.score_checks
        WHERE match_id=md5('volume13') AND reasons=ARRAY['many_wins'] AND approved IS NULL
        AND evidence->'winBursts'=jsonb_build_array(jsonb_build_object('winner',(a+100)::text,'matches',13)));
END $$;

ROLLBACK;
