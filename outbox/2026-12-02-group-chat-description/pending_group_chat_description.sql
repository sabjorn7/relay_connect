-- Add group descriptions while preserving existing chat grants and the title-only invite RPC.
begin;

alter table public.chats
    add column description text
        constraint chats_description_length check (pg_catalog.char_length(description) <= 500);

create function public.check_group_chat_description_author()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
    v_creator uuid;
begin
    if tg_op = 'INSERT' then
        if new.description is null then
            return new;
        end if;
        v_creator := new.creator;
    else
        if new.description is not distinct from old.description then
            return new;
        end if;
        v_creator := old.creator;
    end if;

    if new.is_group is not true or auth.uid() is null or auth.uid() is distinct from v_creator then
        raise exception 'Only the group creator can change its description' using errcode = '42501';
    end if;
    return new;
end;
$$;

create trigger trg_check_group_chat_description_author
after insert or update of description on public.chats
for each row execute function public.check_group_chat_description_author();

revoke all on function public.check_group_chat_description_author() from public, anon, authenticated;

-- The two-argument overload leaves existing one-argument callers on the text response.
create function public.preview_group_chat_invite(p_token uuid, p_with_description boolean)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
    select pg_catalog.jsonb_build_object(
        'title', coalesce(nullif(c.title, ''), 'Группа'),
        'description', case when p_with_description then nullif(pg_catalog.btrim(c.description), '') end
    )
    from public.group_chat_invites as i
    join public.chats as c on c.id = i.chat_id
    where i.token = p_token and c.is_group;
$$;

revoke all on function public.preview_group_chat_invite(uuid, boolean) from public, anon, authenticated;
grant execute on function public.preview_group_chat_invite(uuid, boolean) to anon, authenticated;

commit;
