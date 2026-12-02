-- Open Access: core schema, replacing the Airtable base "Open Access" (appbrLESyzc7qVxYM).
--
-- Mapping rules
--   * One table per Airtable table; one column per field (snake_case).
--   * Every table keeps `airtable_id` so the import can be re-run safely and records traced back.
--   * Single/multiple selects are text / text[] checked against `field_options`, which admins edit in
--     /admin just like Airtable's option lists.
--   * Links to one person (Submitted By, Verified By, Assigned To, Claimed By) and to one lead or task
--     are foreign keys. Airtable allowed several; the import reports any record that had more than one.
--   * Links between records of different tracks (Related ...) are join tables, because they are
--     many-to-many in both directions.
--   * Inverse link fields (Cases Submitted, Leads Claimed, Resulting Colonial Law, ...) are not stored:
--     they are the same foreign keys read from the other side.

-- ---------------------------------------------------------------------------------------------
-- Select options (Airtable's single/multiple select choices)
-- ---------------------------------------------------------------------------------------------

create table public.field_options (
  table_name text not null,
  field_name text not null,
  value      text not null,
  color      text,               -- Airtable colour name, e.g. "blueLight2"
  position   int  not null default 0,
  primary key (table_name, field_name, value)
);
comment on table public.field_options is
  'Allowed values for select fields. Edited by admins; existing records keep old values if an option is removed.';

create function public.valid_option(p_table text, p_field text, p_value text)
returns boolean language sql stable as $$
  select p_value is null or exists (
    select 1 from public.field_options
    where table_name = p_table and field_name = p_field and value = p_value
  );
$$;

create function public.valid_options(p_table text, p_field text, p_values text[])
returns boolean language sql stable as $$
  select p_values is null or not exists (
    select 1 from unnest(p_values) v
    where not public.valid_option(p_table, p_field, v)
  );
$$;

-- ---------------------------------------------------------------------------------------------
-- People
-- ---------------------------------------------------------------------------------------------

create table public.volunteers (
  id              uuid primary key default gen_random_uuid(),
  airtable_id     text unique,
  auth_user_id    uuid unique,     -- set when the volunteer first signs in (see auth trigger)
  name            text not null,
  email           text not null check (email like '%_@_%'),
  roles           text[] not null default '{}' check (public.valid_options('volunteers', 'roles', roles)),
  location        text,
  join_date       date,
  status          text not null default 'Onboarding' check (public.valid_option('volunteers', 'status', status)),
  notes           text,
  hours_per_week  text check (public.valid_option('volunteers', 'hours_per_week', hours_per_week)),
  skills          text,
  heard_about     text,
  track_interest  text[] not null default '{}' check (public.valid_options('volunteers', 'track_interest', track_interest)),
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now()
);
create unique index volunteers_email_key on public.volunteers (lower(email));
comment on table public.volunteers is
  'Everyone contributing research, development, data entry, or review to Open Access. Never public.';

-- ---------------------------------------------------------------------------------------------
-- Volunteer portal: tasks, resources, leads
-- ---------------------------------------------------------------------------------------------

create table public.research_tasks (
  id               uuid primary key default gen_random_uuid(),
  airtable_id      text unique,
  name             text not null,
  track            text check (public.valid_option('research_tasks', 'track', track)),
  task_types       text[] not null default '{}' check (public.valid_options('research_tasks', 'task_types', task_types)),
  description      text,
  instructions     text,            -- Markdown (Airtable rich text)
  difficulty       text check (public.valid_option('research_tasks', 'difficulty', difficulty)),
  deadline         date,
  task_status      text not null default 'Unassigned' check (public.valid_option('research_tasks', 'task_status', task_status)),
  submit_form_link text,            -- Airtable form URL; replaced by the website forms at cutover
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now()
);

create table public.task_assignees (
  task_id      uuid not null references public.research_tasks (id) on delete cascade,
  volunteer_id uuid not null references public.volunteers (id) on delete cascade,
  primary key (task_id, volunteer_id)
);

create table public.resources (
  id             uuid primary key default gen_random_uuid(),
  airtable_id    text unique,
  title          text not null,
  resource_type  text check (public.valid_option('resources', 'resource_type', resource_type)),
  tracks         text[] not null default '{}' check (public.valid_options('resources', 'tracks', tracks)),
  content        text,              -- Markdown (Airtable rich text)
  link           text,
  show_in_portal boolean not null default false,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now()
);

create table public.task_resources (
  task_id     uuid not null references public.research_tasks (id) on delete cascade,
  resource_id uuid not null references public.resources (id) on delete cascade,
  primary key (task_id, resource_id)
);

create table public.research_leads (
  id               uuid primary key default gen_random_uuid(),
  airtable_id      text unique,
  lead             text,
  lead_type        text check (public.valid_option('research_leads', 'lead_type', lead_type)),
  notes            text,
  country_region   text,
  year             text,            -- year or range, e.g. 1913 or 1899-1902
  research_task_id uuid references public.research_tasks (id) on delete set null,
  lead_status      text not null default 'Open' check (public.valid_option('research_leads', 'lead_status', lead_status)),
  claimed_by       uuid references public.volunteers (id) on delete set null,
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now()
);
create index on public.research_leads (research_task_id);
create index on public.research_leads (claimed_by);

-- "Related Leads" / "Linked from other leads": one directed pair per link.
create table public.lead_relations (
  lead_id         uuid not null references public.research_leads (id) on delete cascade,
  related_lead_id uuid not null references public.research_leads (id) on delete cascade,
  primary key (lead_id, related_lead_id),
  check (lead_id <> related_lead_id)
);

-- ---------------------------------------------------------------------------------------------
-- Research tracks. Shared workflow columns are repeated in each table on purpose: the tables stay
-- independent, and each mirrors one Airtable table and one submission form.
-- ---------------------------------------------------------------------------------------------

-- Track 2 (Airtable order kept for familiarity: Colonial Laws first, as the harm side)
create table public.colonial_laws (
  id                        uuid primary key default gen_random_uuid(),
  airtable_id               text unique,
  law_name                  text not null,
  year_enacted              int,
  colonial_power            text check (public.valid_option('colonial_laws', 'colonial_power', colonial_power)),
  colony_territory          text,
  target_community          text,
  country_region            text,
  instrument_type           text check (public.valid_option('colonial_laws', 'instrument_type', instrument_type)),
  mechanism                 text[] not null default '{}' check (public.valid_options('colonial_laws', 'mechanism', mechanism)),
  other_description         text,
  estimated_value_extracted text,
  summary                   text,
  analysis                  text,
  source_1                  text,
  source_2                  text,
  source_3                  text,
  source_text               text,
  country_code              text,
  latitude                  numeric(8,5) check (latitude between -90 and 90),
  longitude                 numeric(8,5) check (longitude between -180 and 180),
  task_status               text not null default 'Unassigned' check (public.valid_option('colonial_laws', 'task_status', task_status)),
  submitted_by              uuid references public.volunteers (id) on delete set null,
  verified_by               uuid references public.volunteers (id) on delete set null,
  assigned_to               uuid references public.volunteers (id) on delete set null,
  source_lead_id            uuid references public.research_leads (id) on delete set null,
  submitter_email           text,   -- Airtable-form era: matched to a volunteer by trigger
  email_not_matched         boolean not null default false,
  created_at                timestamptz not null default now(),
  updated_at                timestamptz not null default now()
);

-- Track 1
create table public.reparations_cases (
  id                    uuid primary key default gen_random_uuid(),
  airtable_id           text unique,
  case_name             text not null,
  year                  int,
  country               text,
  region                text,
  claimant_community    text,
  mechanism             text[] not null default '{}' check (public.valid_options('reparations_cases', 'mechanism', mechanism)),
  other_description     text,
  outcome_types         text[] not null default '{}' check (public.valid_options('reparations_cases', 'outcome_types', outcome_types)),
  amount_monetary_usd   numeric(18,0),
  amount_land           text,
  reparations_status    text check (public.valid_option('reparations_cases', 'reparations_status', reparations_status)),
  legal_mechanisms      text[] not null default '{}' check (public.valid_options('reparations_cases', 'legal_mechanisms', legal_mechanisms)),
  case_summary          text,
  context               text,
  source_1              text,
  source_2              text,
  source_3              text,
  source_text           text,
  legacy_research_leads text,       -- stray text field "Research Leads" in Airtable; kept, not shown
  country_code          text,
  latitude              numeric(8,5) check (latitude between -90 and 90),
  longitude             numeric(8,5) check (longitude between -180 and 180),
  task_status           text not null default 'Unassigned' check (public.valid_option('reparations_cases', 'task_status', task_status)),
  submitted_by          uuid references public.volunteers (id) on delete set null,
  verified_by           uuid references public.volunteers (id) on delete set null,
  assigned_to           uuid references public.volunteers (id) on delete set null,
  source_lead_id        uuid references public.research_leads (id) on delete set null,
  submitter_email       text,
  email_not_matched     boolean not null default false,
  created_at            timestamptz not null default now(),
  updated_at            timestamptz not null default now()
);

-- Track 3
create table public.modern_cases (
  id                  uuid primary key default gen_random_uuid(),
  airtable_id         text unique,
  case_name           text not null,
  years               text,
  country_region      text,
  sectors             text[] not null default '{}' check (public.valid_options('modern_cases', 'sectors', sectors)),
  affected_community  text,
  responsible_party   text,
  legal_actions       text[] not null default '{}' check (public.valid_options('modern_cases', 'legal_actions', legal_actions)),
  court_forum         text,
  case_status         text check (public.valid_option('modern_cases', 'case_status', case_status)),
  compensation_remedy text,
  mechanism           text[] not null default '{}' check (public.valid_options('modern_cases', 'mechanism', mechanism)),
  other_description   text,
  summary             text,
  analysis            text,
  source_1            text,
  source_2            text,
  source_3            text,
  source_text         text,
  country_code        text,
  latitude            numeric(8,5) check (latitude between -90 and 90),
  longitude           numeric(8,5) check (longitude between -180 and 180),
  task_status         text not null default 'Unassigned' check (public.valid_option('modern_cases', 'task_status', task_status)),
  submitted_by        uuid references public.volunteers (id) on delete set null,
  verified_by         uuid references public.volunteers (id) on delete set null,
  assigned_to         uuid references public.volunteers (id) on delete set null,
  source_lead_id      uuid references public.research_leads (id) on delete set null,
  submitter_email     text,
  email_not_matched   boolean not null default false,
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now()
);

-- Track 4
create table public.modern_laws (
  id                 uuid primary key default gen_random_uuid(),
  airtable_id        text unique,
  name               text not null,
  year               text,
  country_region     text,
  level              text check (public.valid_option('modern_laws', 'level', level)),
  issued_by          text,
  instrument_type    text check (public.valid_option('modern_laws', 'instrument_type', instrument_type)),
  direction          text check (public.valid_option('modern_laws', 'direction', direction)),
  affected_community text,
  current_status     text check (public.valid_option('modern_laws', 'current_status', current_status)),
  mechanism          text[] not null default '{}' check (public.valid_options('modern_laws', 'mechanism', mechanism)),
  other_description  text,
  summary            text,
  analysis           text,
  source_1           text,
  source_2           text,
  source_3           text,
  source_text        text,
  country_code       text,
  latitude           numeric(8,5) check (latitude between -90 and 90),
  longitude          numeric(8,5) check (longitude between -180 and 180),
  task_status        text not null default 'Unassigned' check (public.valid_option('modern_laws', 'task_status', task_status)),
  submitted_by       uuid references public.volunteers (id) on delete set null,
  verified_by        uuid references public.volunteers (id) on delete set null,
  assigned_to        uuid references public.volunteers (id) on delete set null,
  source_lead_id     uuid references public.research_leads (id) on delete set null,
  submitter_email    text,
  email_not_matched  boolean not null default false,
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now()
);

-- Links between tracks (each Airtable link pair becomes one join table)
create table public.colonial_law_reparations_cases (
  colonial_law_id     uuid not null references public.colonial_laws (id) on delete cascade,
  reparations_case_id uuid not null references public.reparations_cases (id) on delete cascade,
  primary key (colonial_law_id, reparations_case_id)
);
create table public.colonial_law_modern_cases (
  colonial_law_id uuid not null references public.colonial_laws (id) on delete cascade,
  modern_case_id  uuid not null references public.modern_cases (id) on delete cascade,
  primary key (colonial_law_id, modern_case_id)
);
create table public.colonial_law_modern_laws (
  colonial_law_id uuid not null references public.colonial_laws (id) on delete cascade,
  modern_law_id   uuid not null references public.modern_laws (id) on delete cascade,
  primary key (colonial_law_id, modern_law_id)
);
create table public.reparations_case_modern_cases (
  reparations_case_id uuid not null references public.reparations_cases (id) on delete cascade,
  modern_case_id      uuid not null references public.modern_cases (id) on delete cascade,
  primary key (reparations_case_id, modern_case_id)
);
create table public.modern_case_modern_laws (
  modern_case_id uuid not null references public.modern_cases (id) on delete cascade,
  modern_law_id  uuid not null references public.modern_laws (id) on delete cascade,
  primary key (modern_case_id, modern_law_id)
);

-- ---------------------------------------------------------------------------------------------
-- Apprenticeship marketplace
-- ---------------------------------------------------------------------------------------------

create table public.apprenticeships (
  id                       uuid primary key default gen_random_uuid(),
  airtable_id              text unique,
  opportunity_name         text not null,
  craft_skill              text,
  location                 text,
  country                  text,
  description              text,
  duration                 text,
  apprentice_level         text check (public.valid_option('apprenticeships', 'apprentice_level', apprentice_level)),
  tech_integration         boolean not null default false,
  tech_integration_details text,
  heritage_focus           boolean not null default false,
  heritage_focus_details   text,
  cost_stipend             text,
  how_to_apply             text,
  images                   jsonb not null default '[]',  -- [{path, name, type}] in Storage bucket "apprenticeships"
  organization_name        text,
  organization_location    text,
  organization_website     text,
  about_organization       text,
  organization_logo        jsonb not null default '[]',
  contact_person           text,
  contact_email            text,
  contact_phone            text,
  verified_date            date,
  country_code             text,
  latitude                 numeric(8,5) check (latitude between -90 and 90),
  longitude                numeric(8,5) check (longitude between -180 and 180),
  task_status              text not null default 'Unassigned' check (public.valid_option('apprenticeships', 'task_status', task_status)),
  submitted_by             uuid references public.volunteers (id) on delete set null,
  verified_by              uuid references public.volunteers (id) on delete set null,
  assigned_to              uuid references public.volunteers (id) on delete set null,
  submitter_email          text,
  email_not_matched        boolean not null default false,
  created_at               timestamptz not null default now(),
  updated_at               timestamptz not null default now()
);

-- Indexes the admin grids and public pages use
create index on public.colonial_laws (task_status);
create index on public.reparations_cases (task_status);
create index on public.modern_cases (task_status);
create index on public.modern_laws (task_status);
create index on public.apprenticeships (task_status);
create index on public.colonial_laws (source_lead_id);
create index on public.reparations_cases (source_lead_id);
create index on public.modern_cases (source_lead_id);
create index on public.modern_laws (source_lead_id);

-- ---------------------------------------------------------------------------------------------
-- Record history (Airtable's revision history): who changed what, and when
-- ---------------------------------------------------------------------------------------------

create table public.record_history (
  id          bigint generated always as identity primary key,
  table_name  text not null,
  record_id   uuid not null,
  action      text not null check (action in ('insert', 'update', 'delete')),
  changed_by  uuid,                 -- volunteers.id of the signed-in person, null for imports and triggers
  changed_at  timestamptz not null default now(),
  old_values  jsonb,                -- only the fields that changed
  new_values  jsonb
);
create index on public.record_history (table_name, record_id, changed_at desc);
