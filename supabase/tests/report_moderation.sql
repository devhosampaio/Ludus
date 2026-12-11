-- All fixtures and mutations are rolled back. Run after the migration.
begin;
select set_config('request.jwt.claim.role','service_role',true);
do $test$
declare
 actor uuid:=gen_random_uuid(); target uuid:=gen_random_uuid(); reporter uuid:=gen_random_uuid();
 review uuid; comment uuid; report uuid; c uuid; cc uuid; v timestamptz; j uuid; result jsonb; n integer;
begin
 insert into auth.users(id,raw_app_meta_data,raw_user_meta_data)
 values(actor,'{"role":"admin"}',jsonb_build_object('username','qa_'||substr(actor::text,1,8))),
 (target,'{}',jsonb_build_object('username','qa_'||substr(target::text,1,8))),
 (reporter,'{}',jsonb_build_object('username','qa_'||substr(reporter::text,1,8)));
 insert into public.profiles(id,username) values
 (actor,'qa_'||substr(actor::text,1,8)),(target,'qa_'||substr(target::text,1,8)),(reporter,'qa_'||substr(reporter::text,1,8))
 on conflict(id) do nothing;
 insert into public.reviews(user_id,game_id,rating,body,status)
 select target,id,5,'QA moderation snapshot','playing' from public.games limit 1 returning id into review;
 insert into public.review_comments(review_id,user_id,body) values(review,target,'QA comment snapshot') returning id into comment;
 insert into public.review_reports(reporter_id,review_id,reason,details) values(reporter,review,'other','Isolated transaction test') returning id into report;
 select id,updated_at into c,v from public.moderation_cases where source_report_id=report and source_kind='review';
 if c is null then raise exception 'Review report was not captured'; end if;
 insert into public.comment_reports(reporter_id,comment_id,reason,details) values(reporter,comment,'other','Isolated transaction test') returning id into report;
 select id into cc from public.moderation_cases where source_report_id=report and source_kind='comment';
 if cc is null then raise exception 'Comment report was not captured'; end if;
 if has_table_privilege('authenticated','public.moderation_cases','select') or
 has_function_privilege('authenticated','public.moderate_case(uuid,uuid,text,text,timestamptz,integer)','execute') then
 raise exception 'Moderation data or RPC exposed to ordinary clients'; end if;
 begin
 perform public.moderate_case(c,reporter,'start','',v);
 raise exception 'Non-admin accepted';
 exception when insufficient_privilege then null; end;
 perform public.moderate_case(c,actor,'start','',v);
 begin
 perform public.moderate_case(c,actor,'dismiss','Stale decision',v);
 raise exception 'Stale decision accepted';
 exception when serialization_failure then null; end;
 select updated_at into v from public.moderation_cases where id=c;
 perform public.moderate_case(c,actor,'remove_content','Isolated test decision',v);
 if not (select moderation_hidden from public.reviews where id=review) then raise exception 'Review was not hidden'; end if;
 execute 'set local role authenticated';
 select count(*) into n from public.reviews where id=review;
 if n<>0 then raise exception 'Hidden review publicly visible'; end if;
 select count(*) into n from public.review_comments where id=comment;
 if n<>0 then raise exception 'Comment on hidden review publicly visible'; end if;
 execute 'reset role';
 select updated_at into v from public.moderation_cases where id=c;
 perform public.moderate_case(c,actor,'restore','Restore isolated fixture',v);
 if (select moderation_hidden from public.reviews where id=review) then raise exception 'Review was not restored'; end if;
 select updated_at into v from public.moderation_cases where id=cc;
 perform public.moderate_case(cc,actor,'remove_content','Hide isolated comment',v);
 if not (select moderation_hidden from public.review_comments where id=comment) then raise exception 'Comment was not hidden'; end if;
 select updated_at into v from public.moderation_cases where id=cc;
 perform public.moderate_case(cc,actor,'restore','Restore isolated comment',v);
 select updated_at into v from public.moderation_cases where id=c;
 perform public.moderate_case(c,actor,'dismiss','No actual infringement',v);
 select updated_at into v from public.moderation_cases where id=c;
 perform public.moderate_case(c,actor,'reopen','Reopen isolated fixture',v);
 select updated_at into v from public.moderation_cases where id=c;
 result:=public.moderate_case(c,actor,'suspend_prepare','Isolated suspension fixture',v,7);
 j:=(result->>'job_id')::uuid;
 update auth.users set banned_until=now()+interval '7 days' where id=target;
 result:=public.finish_report_suspension(j,actor,true);
 if result->>'state'<>'applied' then raise exception 'Suspension reconciliation failed'; end if;
 result:=public.finish_report_suspension(j,actor,true);
 select count(*) into n from public.admin_audit_logs where details->>'operation_id'=j::text;
 if n<>1 then raise exception 'Suspension audit not idempotent'; end if;
 update auth.users set banned_until=null where id=target;
 select updated_at into v from public.moderation_cases where id=c;
 result:=public.moderate_case(c,actor,'suspend_prepare','Failed suspension fixture',v,7);
 result:=public.finish_report_suspension((result->>'job_id')::uuid,actor,true);
 if result->>'state'<>'failed' then raise exception 'Failed suspension incorrectly confirmed'; end if;
 update public.reviews set body='Edited fixture' where id=review;
 if (select content_body from public.moderation_cases where id=c)<>'QA moderation snapshot' then raise exception 'Evidence snapshot changed'; end if;
 delete from public.reviews where id=review;
 if not exists(select 1 from public.moderation_cases where id=c) or not exists(select 1 from public.moderation_cases where id=cc) then raise exception 'Evidence deleted with original content'; end if;
end $test$;
select 'PASS: capture, permissions, concurrency, visibility, restore, lifecycle, suspension reconciliation and evidence' as result;
rollback;
