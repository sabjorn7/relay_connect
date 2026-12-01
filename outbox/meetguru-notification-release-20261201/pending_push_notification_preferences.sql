-- Apply before deploying web-push-send and the profile. A missing row means enabled.
begin;

create table public.push_notification_preferences (
  user_id uuid not null references public.users(id) on delete cascade,
  category text not null check (category in (
    'direct_message', 'group_message', 'club_message', 'club_post', 'stream'
  )),
  enabled boolean not null,
  primary key (user_id, category)
);

alter table public.push_notification_preferences enable row level security;
revoke all on public.push_notification_preferences from public, anon, authenticated;
grant select, insert on public.push_notification_preferences to authenticated;
-- PostgREST merge-duplicates updates the submitted key columns too. RLS keeps both
-- the original and the resulting row scoped to the current user.
grant update on public.push_notification_preferences to authenticated;
grant select on public.push_notification_preferences to service_role;

create policy push_notification_preferences_select_own
  on public.push_notification_preferences for select to authenticated
  using ((select auth.uid()) = user_id);
create policy push_notification_preferences_insert_own
  on public.push_notification_preferences for insert to authenticated
  with check ((select auth.uid()) = user_id);
create policy push_notification_preferences_update_own
  on public.push_notification_preferences for update to authenticated
  using ((select auth.uid()) = user_id)
  with check ((select auth.uid()) = user_id);

-- Preserve the existing message opt-out. NULL, like TRUE, did not stop Push.
-- users.send_notif stays in place for the existing email preference.
insert into public.push_notification_preferences (user_id, category, enabled)
select u.id, c.category, false
from public.users u
cross join (values ('direct_message'), ('group_message'), ('club_message'), ('club_post')) c(category)
where u.send_notif is false;

commit;
