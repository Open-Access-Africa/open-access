# Moving from Airtable to Supabase

Open Access is moving its data, automations and admin work out of Airtable and into the website:
a Supabase (Postgres) database behind the Next.js site on Vercel, with an admin area at `/admin`.

**Decisions (2 December 2026)**

| Question | Decision |
|---|---|
| Database | Supabase: Postgres, sign-in and file storage |
| Admin interface | Built into the site at `/admin`, limited by each person's role |
| Switch-over | Build and test first; then a short freeze, a final import, and one switch. Airtable stays the live system until then |
| Claude drafting pipeline (PR #16) | A later phase, after the move |

Airtable stays the source of truth until the switch. Nothing in this plan changes Airtable before then.

## Phases

| # | Phase | What it delivers | Status |
|---|---|---|---|
| 1 | Database | Tables, select options, automations as triggers, access rules, record history, tests | This pull request |
| 2 | Import | Script that copies every Airtable record, link and attachment into Supabase, safe to re-run; a check report (counts, broken links, people links with more than one person) | Next |
| 3 | Sign-in | Email link sign-in for Active volunteers; roles from the Volunteers table | |
| 4 | Public site on Supabase | Archive, globe and case files read the `public_*` views, behind a switch so we can fall back to Airtable | |
| 5 | Admin `/admin` | Airtable-style grids (sort, filter, search, inline edit), record pages with linked records, review queue, leads board, volunteers, select options, record history | |
| 6 | Volunteer portal and forms | Tasks, leads (claim and release), resources; built-in submission forms; Discord message on each submission | |
| 7 | Switch-over | Freeze Airtable, final import, compare counts, switch the site, set Airtable to read-only, update the guides | |
| 8 | Later | Staging tables and reviewer claiming for Claude drafts (PR #16) | |

## How Airtable maps to the database

Each Airtable table becomes one table, each field one column (in `snake_case`), and every record keeps
its Airtable ID in `airtable_id`. The full definitions are in `supabase/migrations/`.

| Airtable | Database |
|---|---|
| Volunteers | `volunteers` (never public) |
| Research Tasks, Resources, Research Leads | `research_tasks`, `resources`, `research_leads` |
| Colonial Laws, Reparations Cases, Modern Cases, Modern Laws and Policies | `colonial_laws`, `reparations_cases`, `modern_cases`, `modern_laws` |
| Apprenticeship Opportunities | `apprenticeships` (images and logos move to Supabase Storage) |
| Single and multiple select options | `field_options`, edited by admins in `/admin` |
| Related … links between tracks | Join tables, e.g. `colonial_law_reparations_cases` |
| Submitted By, Verified By, Assigned To, Claimed By, Source Lead, Research Task | One linked record each (Airtable allowed several; the import lists any record that had more than one) |
| Inverse links (Cases Submitted, Leads Claimed, Resulting Colonial Law, …) | Not stored; read from the other side |
| Created and Last Modified times | `created_at`, `updated_at` |
| Revision history | `record_history`: who changed which fields, and when |
| Enter email, Email Not Matched | `submitter_email`, `email_not_matched`, kept for entries from the Airtable-form era |
| Reparations Cases → "Research Leads" (a stray text field) | `legacy_research_leads`, kept but not shown |

## Automations

| Airtable automation | Replaced by |
|---|---|
| Link … submitter by email (×5) | Trigger `match_submitter_by_email`. Website forms fill Submitted By from the sign-in, so this only matters for imported entries |
| Sync lead status with reparations case | Trigger `sync_lead_status_from_entry`, now on all four research tracks: Published → lead Done, In Review → lead Claimed |
| Set lead to Claimed when Claimed By is filled | Trigger `mark_lead_claimed`; volunteers claim with `claim_lead()` and release with `release_lead()` |
| Zapier: new submission → Discord | The website's submit action posts to the Discord webhook (phase 6). Turn off the Zaps at the switch-over |

## Who can see and change what

| | Public | Volunteer (Active) | QA reviewer | Admin |
|---|---|---|---|---|
| Published entries, public fields | ✓ | ✓ | ✓ | ✓ |
| Tasks, leads, resources | | read | read | edit |
| Claim and release a lead | | own | own | any |
| Submit an entry | | as themselves, as Submitted | ✓ | ✓ |
| Edit an entry | | own, until review starts | any | any |
| Set Task Status, Verified By | | | ✓ | ✓ |
| Delete an entry | | | | ✓ |
| Volunteers (emails, notes) | | own row only | names only | ✓ |
| Select options, record history | | | | ✓ |

Volunteers whose Status is Onboarding or Inactive can sign in but see nothing until an admin sets them to Active.

## Setting up Supabase (one-time, for the admin)

1. Create a project at supabase.com (free plan). Choose a region close to most volunteers.
2. Apply the migrations: open **SQL Editor** and run the files in `supabase/migrations/` in order,
   or with the Supabase CLI run `supabase link` then `supabase db push`.
3. In Vercel → Settings → Environment Variables, add (Production and Preview):
   - `NEXT_PUBLIC_SUPABASE_URL` and `NEXT_PUBLIC_SUPABASE_ANON_KEY` (safe in the browser; access rules apply)
   - `SUPABASE_SERVICE_ROLE_KEY` (server only, bypasses access rules; used by the import script; never in code or chat)

## Running the tests

```
cd supabase
npm install
npm test
```

The tests run every migration against an in-process Postgres with a stand-in for Supabase's sign-in
tables, then check each automation and access rule.
