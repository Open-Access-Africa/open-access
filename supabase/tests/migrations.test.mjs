// Runs every migration against an in-process Postgres (PGlite) with a stand-in for Supabase's
// auth schema, then checks the Airtable automations and the access rules.
// Run: cd supabase && npm install && npm test

import { test, before } from "node:test";
import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import { PGlite } from "@electric-sql/pglite";

const here = dirname(fileURLToPath(import.meta.url));
const migrationsDir = join(here, "..", "migrations");
let db;

// What Supabase provides before our migrations run.
const SUPABASE_STANDIN = `
  create role anon nologin;
  create role authenticated nologin;
  create schema auth;
  create table auth.users (id uuid primary key, email text);
  create function auth.uid() returns uuid language sql stable as
    $$ select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $$;
  grant usage on schema public, auth to anon, authenticated;
  grant execute on function auth.uid() to anon, authenticated;
`;

const ids = {};

async function asUser(authId, fn) {
  await db.exec(`set role authenticated; select set_config('request.jwt.claim.sub', '${authId}', false);`);
  try {
    return await fn();
  } finally {
    await db.exec(`reset role; select set_config('request.jwt.claim.sub', '', false);`);
  }
}

async function asAnon(fn) {
  await db.exec(`set role anon;`);
  try {
    return await fn();
  } finally {
    await db.exec(`reset role;`);
  }
}

const one = async (sql, params) => (await db.query(sql, params)).rows[0];

before(async () => {
  db = new PGlite();
  await db.exec(SUPABASE_STANDIN);
  for (const file of readdirSync(migrationsDir).filter((f) => f.endsWith(".sql")).sort()) {
    await db.exec(readFileSync(join(migrationsDir, file), "utf8"));
  }

  // People: an admin, a QA reviewer, two researchers, one inactive volunteer.
  const people = [
    ["admin", "Admin Person", "admin@example.org", "{Admin}", "Active"],
    ["qa", "Quinn Reviewer", "qa@example.org", "{\"QA reviewer\"}", "Active"],
    ["ann", "Ann Researcher", "ann@example.org", "{Researcher}", "Active"],
    ["ben", "Ben Researcher", "Ben@Example.org", "{Researcher}", "Active"],
    ["old", "Former Volunteer", "old@example.org", "{Researcher}", "Inactive"],
  ];
  for (const [key, name, email, roles, status] of people) {
    const v = await one(
      `insert into volunteers (name, email, roles, status) values ($1, $2, $3, $4) returning id`,
      [name, email, roles, status],
    );
    ids[key] = v.id;
    // Signing in creates an auth user; the trigger links it to the volunteer by email (any case).
    const authId = crypto.randomUUID();
    ids[`${key}Auth`] = authId;
    await db.query(`insert into auth.users (id, email) values ($1, $2)`, [authId, email.toLowerCase()]);
  }

  const task = await one(`insert into research_tasks (name, track) values ('Colonial Laws – Africa', 'Colonial Laws') returning id`);
  ids.task = task.id;
  for (const key of ["lead1", "lead2", "lead3"]) {
    const l = await one(`insert into research_leads (lead, research_task_id) values ($1, $2) returning id`, [key, task.id]);
    ids[key] = l.id;
  }
});

test("signing in links the login to the volunteer with that email", async () => {
  const v = await one(`select auth_user_id from volunteers where id = $1`, [ids.ben]);
  assert.equal(v.auth_user_id, ids.benAuth);
});

test("select options are seeded and enforced", async () => {
  const n = await one(`select count(*)::int n from field_options`);
  assert.equal(n.n, 229);
  await assert.rejects(
    db.query(`insert into colonial_laws (law_name, colonial_power) values ('X', 'Atlantis')`),
    /check/i,
  );
  await assert.rejects(
    db.query(`insert into colonial_laws (law_name, mechanism) values ('X', '{Taxation,Nonsense}')`),
    /check/i,
  );
  const ok = await one(
    `insert into colonial_laws (law_name, colonial_power, mechanism) values ('Bond of 1844', 'British Empire', '{Taxation}') returning id`,
  );
  assert.ok(ok.id);
});

test("automation: submitter email fills Submitted By for Active volunteers, else flags it", async () => {
  const matched = await one(
    `insert into reparations_cases (case_name, submitter_email) values ('Case A', ' ANN@example.org ')
     returning submitted_by, email_not_matched`,
  );
  assert.equal(matched.submitted_by, ids.ann);
  assert.equal(matched.email_not_matched, false);

  const inactive = await one(
    `insert into reparations_cases (case_name, submitter_email) values ('Case B', 'old@example.org')
     returning submitted_by, email_not_matched`,
  );
  assert.equal(inactive.submitted_by, null);
  assert.equal(inactive.email_not_matched, true);
});

test("automation: filling Claimed By sets the lead to Claimed", async () => {
  const l = await one(`update research_leads set claimed_by = $1 where id = $2 returning lead_status`, [ids.ann, ids.lead1]);
  assert.equal(l.lead_status, "Claimed");
});

test("automation: entry status keeps its source lead in step (all tracks)", async () => {
  const e = await one(
    `insert into modern_laws (name, source_lead_id, task_status) values ('Law', $1, 'Submitted') returning id`,
    [ids.lead1],
  );
  await db.query(`update modern_laws set task_status = 'Published' where id = $1`, [e.id]);
  assert.equal((await one(`select lead_status from research_leads where id = $1`, [ids.lead1])).lead_status, "Done");
  await db.query(`update modern_laws set task_status = 'In Review' where id = $1`, [e.id]);
  assert.equal((await one(`select lead_status from research_leads where id = $1`, [ids.lead1])).lead_status, "Claimed");
});

test("volunteers claim open leads through claim_lead(); a claimed lead cannot be taken", async () => {
  await asUser(ids.benAuth, () => db.query(`select claim_lead($1)`, [ids.lead2]));
  const l = await one(`select claimed_by, lead_status from research_leads where id = $1`, [ids.lead2]);
  assert.equal(l.claimed_by, ids.ben);
  assert.equal(l.lead_status, "Claimed");
  await assert.rejects(asUser(ids.annAuth, () => db.query(`select claim_lead($1)`, [ids.lead2])), /not open/);
  // Volunteers cannot edit leads directly.
  const r = await asUser(ids.annAuth, () => db.query(`update research_leads set notes = 'x' where id = $1`, [ids.lead3]));
  assert.equal(r.affectedRows, 0);
});

test("inactive volunteers can sign in but see nothing", async () => {
  const r = await asUser(ids.oldAuth, () => db.query(`select * from research_tasks`));
  assert.equal(r.rows.length, 0);
  await assert.rejects(asUser(ids.oldAuth, () => db.query(`select claim_lead($1)`, [ids.lead3])), /active volunteers/);
});

test("researchers submit as themselves, see only their own entries, and lose edit rights at review", async () => {
  const mine = await asUser(ids.annAuth, () =>
    one(`insert into colonial_laws (law_name, submitted_by, task_status) values ('Ann law', $1, 'Submitted') returning id`, [ids.ann]),
  );
  await assert.rejects(
    asUser(ids.annAuth, () =>
      db.query(`insert into colonial_laws (law_name, submitted_by, task_status) values ('Sneaky', $1, 'Published')`, [ids.ann]),
    ),
    /row-level security/,
  );
  await assert.rejects(
    asUser(ids.annAuth, () =>
      db.query(`insert into colonial_laws (law_name, submitted_by, task_status) values ('As Ben', $1, 'Submitted')`, [ids.ben]),
    ),
    /row-level security/,
  );

  const benSees = await asUser(ids.benAuth, () => db.query(`select id from colonial_laws where id = $1`, [mine.id]));
  assert.equal(benSees.rows.length, 0);

  const edited = await asUser(ids.annAuth, () => db.query(`update colonial_laws set summary = 'Draft' where id = $1`, [mine.id]));
  assert.equal(edited.affectedRows, 1);
  // Ann cannot publish her own entry.
  await assert.rejects(
    asUser(ids.annAuth, () => db.query(`update colonial_laws set task_status = 'Published' where id = $1`, [mine.id])),
    /row-level security/,
  );

  // QA picks it up and verifies it.
  const qa = await asUser(ids.qaAuth, () =>
    db.query(`update colonial_laws set task_status = 'In Review', verified_by = $1 where id = $2`, [ids.qa, mine.id]),
  );
  assert.equal(qa.affectedRows, 1);
  const after = await asUser(ids.annAuth, () => db.query(`update colonial_laws set summary = 'Late edit' where id = $1`, [mine.id]));
  assert.equal(after.affectedRows, 0);

  // Only admins delete.
  const qaDelete = await asUser(ids.qaAuth, () => db.query(`delete from colonial_laws where id = $1`, [mine.id]));
  assert.equal(qaDelete.affectedRows, 0);
});

test("volunteer emails stay private", async () => {
  const own = await asUser(ids.annAuth, () => db.query(`select email from volunteers`));
  assert.deepEqual(own.rows.map((r) => r.email), ["ann@example.org"]);
  const names = await asUser(ids.annAuth, () => db.query(`select * from volunteer_names`));
  assert.equal(names.rows.length, 5);
  assert.ok(!("email" in names.rows[0]));
  const admin = await asUser(ids.adminAuth, () => db.query(`select email from volunteers`));
  assert.equal(admin.rows.length, 5);
  await assert.rejects(asAnon(() => db.query(`select * from volunteers`)), /permission denied/);
  await assert.rejects(asAnon(() => db.query(`select * from volunteer_names`)), /permission denied/);
});

test("the public sees Published entries and public fields only", async () => {
  const pub = await one(
    `insert into colonial_laws (law_name, task_status, submitter_email, airtable_id) values ('Published law', 'Published', 'ann@example.org', 'recPUBLISHED00001') returning id`,
  );
  const draft = await one(`insert into reparations_cases (case_name, task_status) values ('Draft case', 'Submitted') returning id`);
  const pubCase = await one(`insert into reparations_cases (case_name, task_status) values ('Published case', 'Published') returning id`);
  await db.query(`insert into colonial_law_reparations_cases values ($1, $2), ($1, $3)`, [pub.id, draft.id, pubCase.id]);

  const laws = await asAnon(() => db.query(`select * from public_colonial_laws`));
  assert.deepEqual(laws.rows.map((r) => r.law_name), ["Published law"]);
  for (const hidden of ["submitter_email", "submitted_by", "verified_by", "task_status", "source_lead_id"]) {
    assert.ok(!(hidden in laws.rows[0]), `${hidden} must not be public`);
  }
  await assert.rejects(asAnon(() => db.query(`select * from colonial_laws`)), /permission denied/);

  // Related links show only Published entries on both ends, in both directions.
  const rel = await asAnon(() => db.query(`select * from public_related_entries order by from_track`));
  assert.equal(rel.rows.length, 2);
  assert.ok(rel.rows.every((r) => r.from_id !== draft.id && r.to_id !== draft.id));
});

test("record history logs who changed which fields", async () => {
  await asUser(ids.qaAuth, () =>
    db.query(`update reparations_cases set region = 'West Africa' where case_name = 'Case A'`),
  );
  const h = await one(
    `select changed_by, old_values, new_values from record_history
     where table_name = 'reparations_cases' and action = 'update' order by id desc limit 1`,
  );
  assert.equal(h.changed_by, ids.qa);
  assert.deepEqual(Object.keys(h.new_values), ["region"]);
  assert.equal(h.new_values.region, "West Africa");
  const notAdmin = await asUser(ids.qaAuth, () => db.query(`select * from record_history`));
  assert.equal(notAdmin.rows.length, 0);
});
