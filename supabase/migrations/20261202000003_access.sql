-- Open Access: who can see and change what (row-level security), and the public views.
--
-- Roles (from Volunteers -> Role), checked only while the volunteer's Status is Active:
--   Admin        everything, including volunteers, options and deleting records
--   QA reviewer  read and edit every research entry and apprenticeship; set Task Status / Verified By
--   everyone     read tasks, leads and resources; claim leads; submit entries; edit their own
--                entries until a reviewer picks them up
-- The public (not signed in) reads only the public_* views: Published entries, public fields only.
-- The import script and server jobs use the service role, which bypasses these rules.

-- ---------------------------------------------------------------------------------------------
-- Turn on row-level security everywhere; nothing is readable until a policy allows it
-- ---------------------------------------------------------------------------------------------

do $$
declare t text;
begin
  foreach t in array array[
    'field_options','volunteers','research_tasks','task_assignees','resources','task_resources',
    'research_leads','lead_relations','colonial_laws','reparations_cases','modern_cases','modern_laws',
    'colonial_law_reparations_cases','colonial_law_modern_cases','colonial_law_modern_laws',
    'reparations_case_modern_cases','modern_case_modern_laws','apprenticeships','record_history'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
  end loop;
end $$;

-- ---------------------------------------------------------------------------------------------
-- Options: anyone can read (forms and filters need them); admins edit
-- ---------------------------------------------------------------------------------------------

grant select on public.field_options to anon, authenticated;
grant insert, update, delete on public.field_options to authenticated;
create policy "options readable" on public.field_options for select using (true);
create policy "admins edit options" on public.field_options for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

-- ---------------------------------------------------------------------------------------------
-- Volunteers: you see your own row; admins see and manage everyone
-- ---------------------------------------------------------------------------------------------

grant select, insert, update, delete on public.volunteers to authenticated;
create policy "see own volunteer row" on public.volunteers for select to authenticated
  using (auth_user_id = auth.uid() or public.is_admin());
create policy "admins manage volunteers" on public.volunteers for all to authenticated
  using (public.is_admin()) with check (public.is_admin());

-- Reviewers need names (not emails) of other volunteers for Submitted By / Verified By columns.
create view public.volunteer_names with (security_barrier) as
  select id, name, roles, status from public.volunteers
  where public.current_volunteer_id() is not null;
grant select on public.volunteer_names to authenticated;

-- ---------------------------------------------------------------------------------------------
-- Portal tables: active volunteers read; admins write. Leads are claimed via claim_lead().
-- ---------------------------------------------------------------------------------------------

do $$
declare t text;
begin
  foreach t in array array['research_tasks','task_assignees','resources','task_resources',
                           'research_leads','lead_relations'] loop
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
    execute format('create policy "volunteers read" on public.%I for select to authenticated
                    using (public.current_volunteer_id() is not null)', t);
    execute format('create policy "admins write" on public.%I for all to authenticated
                    using (public.is_admin()) with check (public.is_admin())', t);
  end loop;
end $$;

grant execute on function public.claim_lead(uuid), public.release_lead(uuid) to authenticated;

-- ---------------------------------------------------------------------------------------------
-- Research entries and apprenticeships
-- ---------------------------------------------------------------------------------------------

do $$
declare t text;
begin
  foreach t in array array['colonial_laws','reparations_cases','modern_cases','modern_laws','apprenticeships'] loop
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);

    -- Reviewers and admins see everything; volunteers see what they submitted or are assigned.
    execute format('create policy "read entries" on public.%I for select to authenticated using (
        public.is_reviewer()
        or submitted_by = public.current_volunteer_id()
        or assigned_to  = public.current_volunteer_id())', t);

    -- Any active volunteer submits as themselves, as a Submitted entry, unverified.
    execute format('create policy "submit entries" on public.%I for insert to authenticated with check (
        public.is_reviewer()
        or (submitted_by = public.current_volunteer_id()
            and task_status = ''Submitted'' and verified_by is null))', t);

    -- Volunteers edit their own entry until review starts; reviewers edit anything.
    execute format('create policy "edit entries" on public.%I for update to authenticated
        using (public.is_reviewer()
               or (submitted_by = public.current_volunteer_id() and task_status in (''Assigned'', ''Submitted'')))
        with check (public.is_reviewer()
               or (submitted_by = public.current_volunteer_id() and task_status in (''Assigned'', ''Submitted'')
                   and verified_by is null))', t);

    execute format('create policy "admins delete entries" on public.%I for delete to authenticated
        using (public.is_admin())', t);
  end loop;
end $$;

-- Links between tracks: readable by anyone who can read entries; written by reviewers.
do $$
declare t text;
begin
  foreach t in array array['colonial_law_reparations_cases','colonial_law_modern_cases','colonial_law_modern_laws',
                           'reparations_case_modern_cases','modern_case_modern_laws'] loop
    execute format('grant select, insert, delete on public.%I to authenticated', t);
    execute format('create policy "volunteers read links" on public.%I for select to authenticated
                    using (public.current_volunteer_id() is not null)', t);
    execute format('create policy "reviewers write links" on public.%I for all to authenticated
                    using (public.is_reviewer()) with check (public.is_reviewer())', t);
  end loop;
end $$;

-- History: admins only.
grant select on public.record_history to authenticated;
create policy "admins read history" on public.record_history for select to authenticated
  using (public.is_admin());

-- ---------------------------------------------------------------------------------------------
-- Public views: Published entries only, public fields only. No volunteers, emails, workflow
-- fields or source leads. airtable_id is kept so existing /archive/... links keep working.
-- These views run with their owner's rights, so the public never touches the tables directly.
-- ---------------------------------------------------------------------------------------------

create view public.public_colonial_laws as
  select id, airtable_id, law_name, year_enacted, colonial_power, colony_territory, target_community,
         country_region, instrument_type, mechanism, other_description, estimated_value_extracted,
         summary, analysis, source_1, source_2, source_3, source_text,
         country_code, latitude, longitude, created_at, updated_at
  from public.colonial_laws where task_status = 'Published';

create view public.public_reparations_cases as
  select id, airtable_id, case_name, year, country, region, claimant_community, mechanism,
         other_description, outcome_types, amount_monetary_usd, amount_land, reparations_status,
         legal_mechanisms, case_summary, context, source_1, source_2, source_3, source_text,
         country_code, latitude, longitude, created_at, updated_at
  from public.reparations_cases where task_status = 'Published';

create view public.public_modern_cases as
  select id, airtable_id, case_name, years, country_region, sectors, affected_community,
         responsible_party, legal_actions, court_forum, case_status, compensation_remedy, mechanism,
         other_description, summary, analysis, source_1, source_2, source_3, source_text,
         country_code, latitude, longitude, created_at, updated_at
  from public.modern_cases where task_status = 'Published';

create view public.public_modern_laws as
  select id, airtable_id, name, year, country_region, level, issued_by, instrument_type, direction,
         affected_community, current_status, mechanism, other_description, summary, analysis,
         source_1, source_2, source_3, source_text, country_code, latitude, longitude,
         created_at, updated_at
  from public.modern_laws where task_status = 'Published';

create view public.public_apprenticeships as
  select id, airtable_id, opportunity_name, craft_skill, location, country, description, duration,
         apprentice_level, tech_integration, tech_integration_details, heritage_focus,
         heritage_focus_details, cost_stipend, how_to_apply, images, organization_name,
         organization_location, organization_website, about_organization, organization_logo,
         contact_person, contact_email, contact_phone, country_code, latitude, longitude,
         created_at, updated_at
  from public.apprenticeships where task_status = 'Published';
comment on view public.public_apprenticeships is
  'Contact details here are the organization''s public contact, as listed for applicants.';

-- Links between Published entries only, in both directions, as (from_track, from_id, to_track, to_id).
create view public.public_related_entries as
  with links as (
    select 'colonial-laws' a_track, colonial_law_id a_id, 'reparations-cases' b_track, reparations_case_id b_id
      from public.colonial_law_reparations_cases
    union all select 'colonial-laws', colonial_law_id, 'modern-cases', modern_case_id from public.colonial_law_modern_cases
    union all select 'colonial-laws', colonial_law_id, 'modern-laws', modern_law_id from public.colonial_law_modern_laws
    union all select 'reparations-cases', reparations_case_id, 'modern-cases', modern_case_id from public.reparations_case_modern_cases
    union all select 'modern-cases', modern_case_id, 'modern-laws', modern_law_id from public.modern_case_modern_laws
  ),
  published as (
    select 'colonial-laws' track, id from public.colonial_laws where task_status = 'Published'
    union all select 'reparations-cases', id from public.reparations_cases where task_status = 'Published'
    union all select 'modern-cases', id from public.modern_cases where task_status = 'Published'
    union all select 'modern-laws', id from public.modern_laws where task_status = 'Published'
  ),
  both_ways as (
    select a_track from_track, a_id from_id, b_track to_track, b_id to_id from links
    union all select b_track, b_id, a_track, a_id from links
  )
  select l.* from both_ways l
  join published pf on pf.track = l.from_track and pf.id = l.from_id
  join published pt on pt.track = l.to_track and pt.id = l.to_id;

grant select on public.public_colonial_laws, public.public_reparations_cases, public.public_modern_cases,
                public.public_modern_laws, public.public_apprenticeships, public.public_related_entries
  to anon, authenticated;
