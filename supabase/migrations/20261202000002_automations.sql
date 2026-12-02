-- Open Access: sign-in helpers and the Airtable automations, rebuilt as database triggers.
--
-- Airtable automation                                  -> here
--   Link <track> submitter by email (x5)               -> match_submitter_by_email()
--   Sync lead status with reparations case             -> sync_lead_status_from_entry(), now on all four tracks
--   Set lead to Claimed when Claimed By is filled      -> mark_lead_claimed()
--   Zapier: post new submissions to Discord            -> the website's submit action (not in the database)
-- Added because Airtable did it for us:
--   last-modified times                                -> set_updated_at()
--   revision history                                   -> log_record_history()

-- ---------------------------------------------------------------------------------------------
-- Who is signed in
-- ---------------------------------------------------------------------------------------------

-- The signed-in person's volunteer record, only while their status is Active.
create function public.current_volunteer_id()
returns uuid language sql stable security definer set search_path = '' as $$
  select v.id from public.volunteers v
  where v.auth_user_id = auth.uid() and v.status = 'Active';
$$;

create function public.has_role(p_role text)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.volunteers v
    where v.auth_user_id = auth.uid() and v.status = 'Active' and p_role = any (v.roles)
  );
$$;

create function public.is_admin()
returns boolean language sql stable as $$ select public.has_role('Admin'); $$;

create function public.is_reviewer()
returns boolean language sql stable as $$ select public.has_role('Admin') or public.has_role('QA reviewer'); $$;

-- When someone signs in for the first time, connect their login to the volunteer with that email.
create function public.link_auth_user_to_volunteer()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  update public.volunteers
     set auth_user_id = new.id
   where lower(email) = lower(new.email) and auth_user_id is null;
  return new;
end $$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.link_auth_user_to_volunteer();

-- ---------------------------------------------------------------------------------------------
-- updated_at on every table
-- ---------------------------------------------------------------------------------------------

create function public.set_updated_at()
returns trigger language plpgsql as $$
begin
  new.updated_at := now();
  return new;
end $$;

do $$
declare t text;
begin
  foreach t in array array['volunteers','research_tasks','resources','research_leads','colonial_laws',
                           'reparations_cases','modern_cases','modern_laws','apprenticeships'] loop
    execute format('create trigger set_updated_at before update on public.%I
                    for each row execute function public.set_updated_at()', t);
  end loop;
end $$;

-- ---------------------------------------------------------------------------------------------
-- Link submitter by email (replaces the five Airtable automations)
-- When an entry arrives with an email and no Submitted By, find the Active volunteer with that
-- email and fill in Submitted By. If none matches, tick Email Not Matched for review.
-- Entries submitted through the website while signed in already carry Submitted By.
-- ---------------------------------------------------------------------------------------------

create function public.match_submitter_by_email()
returns trigger language plpgsql security definer set search_path = '' as $$
declare v_id uuid;
begin
  if new.submitter_email is null or new.submitted_by is not null then
    return new;
  end if;
  select id into v_id from public.volunteers
   where lower(email) = lower(trim(new.submitter_email)) and status = 'Active'
   limit 1;
  if v_id is not null then
    new.submitted_by := v_id;
    new.email_not_matched := false;
  else
    new.email_not_matched := true;
  end if;
  return new;
end $$;

do $$
declare t text;
begin
  foreach t in array array['colonial_laws','reparations_cases','modern_cases','modern_laws','apprenticeships'] loop
    execute format('create trigger match_submitter_by_email
                    before insert or update of submitter_email, submitted_by on public.%I
                    for each row execute function public.match_submitter_by_email()', t);
  end loop;
end $$;

-- ---------------------------------------------------------------------------------------------
-- Sync lead status with the entry (replaces "Sync lead status with reparations case")
-- Published -> lead Done. In Review (sent back by QA) -> lead Claimed. Other statuses: no change.
-- Airtable only did this for Reparations Cases; here it covers all four research tracks.
-- ---------------------------------------------------------------------------------------------

create function public.sync_lead_status_from_entry()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.source_lead_id is null or new.task_status is not distinct from old.task_status then
    return new;
  end if;
  if new.task_status = 'Published' then
    update public.research_leads set lead_status = 'Done' where id = new.source_lead_id;
  elsif new.task_status = 'In Review' then
    update public.research_leads set lead_status = 'Claimed' where id = new.source_lead_id;
  end if;
  return new;
end $$;

do $$
declare t text;
begin
  foreach t in array array['colonial_laws','reparations_cases','modern_cases','modern_laws'] loop
    execute format('create trigger sync_lead_status
                    after update of task_status on public.%I
                    for each row execute function public.sync_lead_status_from_entry()', t);
  end loop;
end $$;

-- ---------------------------------------------------------------------------------------------
-- Set lead to Claimed when Claimed By is filled (replaces the Airtable automation of that name)
-- ---------------------------------------------------------------------------------------------

create function public.mark_lead_claimed()
returns trigger language plpgsql as $$
begin
  if new.claimed_by is not null and new.lead_status not in ('Claimed', 'Done') then
    new.lead_status := 'Claimed';
  end if;
  return new;
end $$;

create trigger mark_lead_claimed
  before insert or update of claimed_by, lead_status on public.research_leads
  for each row execute function public.mark_lead_claimed();

-- Volunteers claim and release leads through these functions, so they can change only Claimed By.
create function public.claim_lead(p_lead_id uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare v_me uuid := public.current_volunteer_id();
begin
  if v_me is null then
    raise exception 'Only active volunteers can claim leads';
  end if;
  update public.research_leads
     set claimed_by = v_me
   where id = p_lead_id and claimed_by is null and lead_status = 'Open';
  if not found then
    raise exception 'This lead is not open to claim';
  end if;
end $$;

create function public.release_lead(p_lead_id uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare v_me uuid := public.current_volunteer_id();
begin
  update public.research_leads
     set claimed_by = null, lead_status = 'Open'
   where id = p_lead_id and lead_status = 'Claimed'
     and (claimed_by = v_me or public.is_admin());
  if not found then
    raise exception 'You can only release a lead you have claimed';
  end if;
end $$;

-- ---------------------------------------------------------------------------------------------
-- Record history
-- ---------------------------------------------------------------------------------------------

create function public.log_record_history()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  v_old jsonb := case when tg_op <> 'INSERT' then to_jsonb(old) end;
  v_new jsonb := case when tg_op <> 'DELETE' then to_jsonb(new) end;
  v_old_changed jsonb;
  v_new_changed jsonb;
begin
  if tg_op = 'UPDATE' then
    select jsonb_object_agg(key, v_old -> key), jsonb_object_agg(key, value)
      into v_old_changed, v_new_changed
      from jsonb_each(v_new)
     where key <> 'updated_at' and value is distinct from v_old -> key;
    if v_new_changed is null then
      return new;  -- nothing but updated_at changed
    end if;
  else
    v_old_changed := v_old;
    v_new_changed := v_new;
  end if;

  insert into public.record_history (table_name, record_id, action, changed_by, old_values, new_values)
  values (tg_table_name, coalesce(new.id, old.id), lower(tg_op), public.current_volunteer_id(),
          v_old_changed, v_new_changed);
  return coalesce(new, old);
end $$;

do $$
declare t text;
begin
  foreach t in array array['volunteers','research_tasks','resources','research_leads','colonial_laws',
                           'reparations_cases','modern_cases','modern_laws','apprenticeships'] loop
    execute format('create trigger log_record_history after insert or update or delete on public.%I
                    for each row execute function public.log_record_history()', t);
  end loop;
end $$;
