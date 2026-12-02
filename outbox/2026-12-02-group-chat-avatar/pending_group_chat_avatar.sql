-- Requires pending_group_chat_description.sql. No changes to grants or Storage policies.
begin;

alter table public.chats
    add column avatar_path text
        constraint chats_avatar_path_check check (
            avatar_path ~ (
                '^group-avatars/' || id::text ||
                '/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\.(jpg|png|webp)$'
            )
        );

create or replace function public.check_group_chat_description_author()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
    v_creator uuid;
begin
    if tg_op = 'INSERT' then
        if new.description is null and new.avatar_path is null then
            return new;
        end if;
        v_creator := new.creator;
    else
        if new.description is not distinct from old.description
            and new.avatar_path is not distinct from old.avatar_path then
            return new;
        end if;
        v_creator := old.creator;
    end if;

    if new.is_group is not true or auth.uid() is null or auth.uid() is distinct from v_creator then
        raise exception 'Only the group creator can change its description or avatar' using errcode = '42501';
    end if;
    return new;
end;
$$;

create or replace trigger trg_check_group_chat_description_author
after insert or update of description, avatar_path on public.chats
for each row execute function public.check_group_chat_description_author();

create or replace function public.preview_group_chat_invite(p_token uuid, p_with_description boolean)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
    select pg_catalog.jsonb_build_object(
        'title', coalesce(nullif(c.title, ''), 'Группа'),
        'description', case when p_with_description then nullif(pg_catalog.btrim(c.description), '') end,
        'avatar_path', c.avatar_path
    )
    from public.group_chat_invites as i
    join public.chats as c on c.id = i.chat_id
    where i.token = p_token and c.is_group;
$$;

commit;
