begin;
alter table public.reviews add column if not exists moderation_hidden boolean not null default false;
alter table public.review_comments add column if not exists moderation_hidden boolean not null default false;

create table public.moderation_cases (
 id uuid primary key default gen_random_uuid(),
 source_kind text not null check(source_kind in ('review','comment')),
 source_report_id uuid not null,
 reporter_id uuid references public.profiles(id) on delete set null,
 reporter_username text not null,
 target_user_id uuid references public.profiles(id) on delete set null,
 target_username text not null,
 review_id uuid not null,
 comment_id uuid,
 game_title text not null default '',
 content_body text not null default '',
 reason text not null,
 details text not null default '',
 status text not null default 'open' check(status in ('open','in_review','resolved','dismissed')),
 assigned_to uuid references public.profiles(id) on delete set null,
 assigned_username text,
 resolution text,
 resolution_note text,
 created_at timestamptz not null default now(),
 updated_at timestamptz not null default now(),
 unique(source_kind,source_report_id)
);
create index moderation_cases_queue_idx on public.moderation_cases(status,created_at desc,id);
create table public.moderation_events (
 id uuid primary key default gen_random_uuid(),
 case_id uuid not null references public.moderation_cases(id) on delete restrict,
 actor_id uuid references public.profiles(id) on delete set null,
 actor_username text not null,
 action text not null,
 note text not null default '',
 created_at timestamptz not null default now()
);
create index moderation_events_case_idx on public.moderation_events(case_id,created_at);
create table public.moderation_suspensions (
 id uuid primary key default gen_random_uuid(),
 case_id uuid not null references public.moderation_cases(id) on delete restrict,
 actor_id uuid not null references public.profiles(id) on delete restrict,
 target_user_id uuid not null references public.profiles(id) on delete restrict,
 duration_days integer not null check(duration_days between 0 and 3650),
 reason text not null,
 state text not null default 'pending' check(state in ('pending','applied','failed')),
 created_at timestamptz not null default now(),
 finished_at timestamptz
);
create unique index moderation_suspensions_pending_target on public.moderation_suspensions(target_user_id) where state='pending';
alter table public.moderation_cases enable row level security;
alter table public.moderation_events enable row level security;
alter table public.moderation_suspensions enable row level security;
revoke all on public.moderation_cases,public.moderation_events,public.moderation_suspensions from anon,authenticated;
grant all on public.moderation_cases,public.moderation_events,public.moderation_suspensions to service_role;

create function public.capture_moderation_case() returns trigger
language plpgsql security definer set search_path='' as $$
declare rid uuid; cid uuid; target uuid; author text; reporter text; title text; body text;
begin
 if tg_table_name='comment_reports' then
   select c.review_id,c.id,c.user_id,c.body into rid,cid,target,body from public.review_comments c where c.id=new.comment_id;
 else
   rid:=new.review_id;
   select r.user_id,r.body into target,body from public.reviews r where r.id=rid;
 end if;
 select p.username into author from public.profiles p where p.id=target;
 select p.username into reporter from public.profiles p where p.id=new.reporter_id;
 select g.title into title from public.reviews r join public.games g on g.id=r.game_id where r.id=rid;
 insert into public.moderation_cases(source_kind,source_report_id,reporter_id,reporter_username,target_user_id,target_username,review_id,comment_id,game_title,content_body,reason,details,created_at)
 values(case when tg_table_name='comment_reports' then 'comment' else 'review' end,new.id,new.reporter_id,coalesce(reporter,'Conta excluída'),target,coalesce(author,'Conta excluída'),rid,cid,coalesce(title,''),coalesce(body,''),new.reason,new.details,new.created_at)
 on conflict(source_kind,source_report_id) do nothing;
 return new;
end; $$;
revoke all on function public.capture_moderation_case() from public;
create trigger capture_review_report after insert on public.review_reports for each row execute function public.capture_moderation_case();
create trigger capture_comment_report after insert on public.comment_reports for each row execute function public.capture_moderation_case();

insert into public.moderation_cases(source_kind,source_report_id,reporter_id,reporter_username,target_user_id,target_username,review_id,game_title,content_body,reason,details,created_at)
select 'review',q.id,q.reporter_id,coalesce(p.username,'Conta excluída'),r.user_id,coalesce(a.username,'Conta excluída'),r.id,g.title,r.body,q.reason,q.details,q.created_at
from public.review_reports q join public.reviews r on r.id=q.review_id join public.games g on g.id=r.game_id left join public.profiles p on p.id=q.reporter_id left join public.profiles a on a.id=r.user_id
on conflict(source_kind,source_report_id) do nothing;
insert into public.moderation_cases(source_kind,source_report_id,reporter_id,reporter_username,target_user_id,target_username,review_id,comment_id,game_title,content_body,reason,details,created_at)
select 'comment',q.id,q.reporter_id,coalesce(p.username,'Conta excluída'),c.user_id,coalesce(a.username,'Conta excluída'),r.id,c.id,g.title,c.body,q.reason,q.details,q.created_at
from public.comment_reports q join public.review_comments c on c.id=q.comment_id join public.reviews r on r.id=c.review_id join public.games g on g.id=r.game_id left join public.profiles p on p.id=q.reporter_id left join public.profiles a on a.id=c.user_id
on conflict(source_kind,source_report_id) do nothing;

create function public.guard_moderation_flag() returns trigger language plpgsql set search_path='' as $$
begin
 if new.moderation_hidden is distinct from old.moderation_hidden and coalesce(auth.role(),'')<>'service_role' then
   raise exception 'Apenas o serviço de moderação pode alterar a visibilidade.' using errcode='42501';
 end if;
 return new;
end; $$;
create trigger guard_review_moderation before update on public.reviews for each row execute function public.guard_moderation_flag();
create trigger guard_comment_moderation before update on public.review_comments for each row execute function public.guard_moderation_flag();
create policy "Hide moderated reviews" on public.reviews as restrictive for select to anon,authenticated using(not moderation_hidden);
create policy "Hide moderated comments" on public.review_comments as restrictive for select to anon,authenticated using(not moderation_hidden and exists(select 1 from public.reviews r where r.id=review_id));

create function public.moderate_case(p_case uuid,p_actor uuid,p_action text,p_note text,p_version timestamptz,p_days integer default null) returns jsonb
language plpgsql security definer set search_path='' as $$
declare c public.moderation_cases%rowtype; actor_name text; target_role text; job uuid; changed integer; banned timestamptz;
begin
 if not exists(select 1 from auth.users u where u.id=p_actor and u.raw_app_meta_data->>'role'='admin' and (u.banned_until is null or u.banned_until<=now())) then
   raise exception 'Acesso restrito a administradores.' using errcode='42501';
 end if;
 select username into actor_name from public.profiles where id=p_actor;
 select * into c from public.moderation_cases where id=p_case for update;
 if not found then raise exception 'Denúncia não encontrada.' using errcode='P0002'; end if;
 if p_version is null or c.updated_at<>p_version then raise exception 'A denúncia foi alterada. Atualize antes de continuar.' using errcode='40001'; end if;
 p_note:=btrim(coalesce(p_note,''));
 if length(p_note)>2000 then raise exception 'A justificativa deve ter até 2.000 caracteres.'; end if;
 if p_action not in ('start','take_over','dismiss','resolve','remove_content','restore','reopen','suspend_prepare') then raise exception 'Ação inválida.'; end if;
 if p_action<>'start' and length(p_note)<5 then raise exception 'Informe uma justificativa de pelo menos 5 caracteres.'; end if;
 if exists(select 1 from public.moderation_suspensions where case_id=p_case and state='pending') then
   raise exception 'Existe uma suspensão em processamento. Verifique seu resultado antes de continuar.' using errcode='40001';
 end if;
 if p_action='restore' then
   if c.status not in ('resolved','dismissed') or c.resolution<>'remove_content' then raise exception 'Esta decisão não permite restaurar o conteúdo.'; end if;
   if c.source_kind='review' then update public.reviews set moderation_hidden=false where id=c.review_id;
   else update public.review_comments set moderation_hidden=false where id=c.comment_id; end if;
   get diagnostics changed=row_count;
   if changed=0 then raise exception 'O conteúdo foi excluído e não pode ser restaurado.'; end if;
   update public.moderation_cases set status='in_review',assigned_to=p_actor,assigned_username=actor_name,resolution=null,resolution_note=null,updated_at=clock_timestamp() where id=p_case;
 elsif p_action='reopen' then
   if c.status not in ('resolved','dismissed') then raise exception 'Esta denúncia já está aberta.'; end if;
   update public.moderation_cases set status='open',assigned_to=null,assigned_username=null,resolution=null,resolution_note=null,updated_at=clock_timestamp() where id=p_case;
 else
   if c.status in ('resolved','dismissed') then raise exception 'Esta denúncia já foi encerrada.' using errcode='40001'; end if;
   if c.assigned_to is not null and c.assigned_to<>p_actor and p_action<>'take_over' then
     raise exception 'Outro administrador está analisando. Assuma a análise antes de decidir.' using errcode='40001';
   end if;
   if p_action in ('start','take_over') then
     update public.moderation_cases set status='in_review',assigned_to=p_actor,assigned_username=actor_name,updated_at=clock_timestamp() where id=p_case;
   elsif p_action='suspend_prepare' then
     if c.target_user_id is null or c.target_user_id=p_actor then raise exception 'Esta conta não pode ser suspensa por você.'; end if;
     select raw_app_meta_data->>'role',banned_until into target_role,banned from auth.users where id=c.target_user_id;
     if not found or target_role='admin' then raise exception 'Não é permitido suspender este usuário.'; end if;
     if banned>now() then raise exception 'Esta conta já está suspensa.'; end if;
     if p_days is null or p_days not in (0,7,30,90) then raise exception 'Duração inválida.'; end if;
     insert into public.moderation_suspensions(case_id,actor_id,target_user_id,duration_days,reason) values(p_case,p_actor,c.target_user_id,p_days,p_note) returning id into job;
     update public.moderation_cases set status='in_review',assigned_to=p_actor,assigned_username=actor_name,updated_at=clock_timestamp() where id=p_case;
   else
     if p_action='remove_content' then
       if c.source_kind='review' then
         update public.reviews set moderation_hidden=true where id=c.review_id;
       else
         update public.review_comments set moderation_hidden=true where id=c.comment_id;
       end if;
       get diagnostics changed=row_count;
       if changed=0 then raise exception 'O conteúdo já foi excluído. Conclua a análise sem ocultá-lo.'; end if;
     end if;
     update public.moderation_cases set status=case when p_action='dismiss' then 'dismissed' else 'resolved' end,assigned_to=p_actor,assigned_username=actor_name,resolution=p_action,resolution_note=p_note,updated_at=clock_timestamp() where id=p_case;
   end if;
 end if;
 insert into public.moderation_events(case_id,actor_id,actor_username,action,note) values(p_case,p_actor,coalesce(actor_name,'Administrador'),p_action,p_note);
 return jsonb_build_object('job_id',job,'target_user_id',c.target_user_id);
end; $$;
revoke all on function public.moderate_case(uuid,uuid,text,text,timestamptz,integer) from public,anon,authenticated;
grant execute on function public.moderate_case(uuid,uuid,text,text,timestamptz,integer) to service_role;

create function public.finish_report_suspension(p_job uuid,p_actor uuid,p_ready boolean default false) returns jsonb
language plpgsql security definer set search_path='' as $$
declare j public.moderation_suspensions%rowtype; applied boolean; actor_name text;
begin
 if not exists(select 1 from auth.users u where u.id=p_actor and u.raw_app_meta_data->>'role'='admin' and (u.banned_until is null or u.banned_until<=now())) then raise exception 'Acesso restrito.' using errcode='42501'; end if;
 select * into j from public.moderation_suspensions where id=p_job for update;
 if not found then raise exception 'Operação não encontrada.'; end if;
 if j.state<>'pending' then return jsonb_build_object('state',j.state); end if;
 if not p_ready and j.created_at>now()-interval '60 seconds' then raise exception 'Aguarde um minuto antes de verificar a operação.' using errcode='40001'; end if;
 select coalesce(banned_until>now(),false) into applied from auth.users where id=j.target_user_id;
 applied:=coalesce(applied,false);
 select username into actor_name from public.profiles where id=p_actor;
 update public.moderation_suspensions set state=case when applied then 'applied' else 'failed' end,finished_at=clock_timestamp() where id=p_job;
 insert into public.moderation_events(case_id,actor_id,actor_username,action,note) values(j.case_id,p_actor,coalesce(actor_name,'Administrador'),case when applied then 'suspension_applied' else 'suspension_failed' end,j.reason);
 if applied then
   insert into public.admin_audit_logs(actor_id,target_user_id,action,details) values(p_actor,j.target_user_id,'USER_SUSPENDED',jsonb_build_object('case_id',j.case_id,'operation_id',j.id,'reason',j.reason,'duration_days',j.duration_days));
 end if;
 update public.moderation_cases set updated_at=clock_timestamp() where id=j.case_id;
 return jsonb_build_object('state',case when applied then 'applied' else 'failed' end);
end; $$;
revoke all on function public.finish_report_suspension(uuid,uuid,boolean) from public,anon,authenticated;
grant execute on function public.finish_report_suspension(uuid,uuid,boolean) to service_role;
commit;