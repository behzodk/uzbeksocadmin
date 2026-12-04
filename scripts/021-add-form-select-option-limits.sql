begin;

create schema if not exists form_limits;

-- Return only configured choices that have reached their limit.
create or replace function public.get_full_form_select_options(p_form_id uuid)
returns table (field_key text, option text)
language sql
stable
security invoker
set search_path = ''
as $$
  select field.value ->> 'key', quota.key
  from public.forms as form
  cross join lateral jsonb_array_elements(
    case when jsonb_typeof(form.schema -> 'fields') = 'array'
      then form.schema -> 'fields' else '[]'::jsonb end
  ) as field(value)
  cross join lateral jsonb_each(
    case when jsonb_typeof(field.value -> 'option_limits') = 'object'
      then field.value -> 'option_limits' else '{}'::jsonb end
  ) as quota(key, value)
  where form.id = p_form_id
    and field.value ->> 'type' = 'select'
    and (field.value -> 'options') ? quota.key
    and case when jsonb_typeof(quota.value) = 'number' then
      (select count(*)
       from public.form_submissions as submission
       where submission.form_id = form.id
         and jsonb_typeof(submission.answers -> (field.value ->> 'key')) = 'string'
         and btrim(submission.answers ->> (field.value ->> 'key')) = quota.key
      ) >= quota.value::numeric
    else false end;
$$;

revoke all on function public.get_full_form_select_options(uuid) from public;
grant execute on function public.get_full_form_select_options(uuid) to anon, authenticated, service_role;

create or replace function form_limits.enforce_select_option_limits()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  full_option record;
begin
  -- Serialize inserts for this form until the transaction commits.
  perform 1 from public.forms where id = new.form_id for no key update;

  select choice.field_key, choice.option into full_option
  from public.get_full_form_select_options(new.form_id) as choice
  where jsonb_typeof(new.answers -> choice.field_key) = 'string'
    and btrim(new.answers ->> choice.field_key) = choice.option
  limit 1;

  if found then
    raise sqlstate 'PT409'
      using message = 'FORM_SELECT_OPTION_FULL',
            detail = jsonb_build_object('field_key', full_option.field_key, 'option', full_option.option)::text;
  end if;

  return new;
end;
$$;

revoke all on function form_limits.enforce_select_option_limits() from public, anon, authenticated;

create or replace trigger enforce_form_select_option_limits
before insert on public.form_submissions
for each row execute function form_limits.enforce_select_option_limits();

commit;
