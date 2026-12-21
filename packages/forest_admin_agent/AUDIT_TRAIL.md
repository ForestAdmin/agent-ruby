# Audit trail

Capture who changed what (before/after) for every change Forest performs through its data layer, and
persist it into a SQL database. Built into the agent: it turns on as soon as an audit-trail **database
is configured**, and stays completely off otherwise.

Two parts, both internal:

- **Capture** (`ForestAdminAgent::AuditTrail::Capture`) — datasource-agnostic. It instruments every
  collection through the customizer hooks, so it behaves the same whether the audited datasource is
  ActiveRecord, Mongoid, etc.
- **Storage** (`ForestAdminAgent::AuditTrail::Store`) — ActiveRecord-backed. It creates the `forest`
  schema and creates/evolves the `audit_logs` table through versioned migrations, and reads the
  per-record history back for the routes below.

Storage uses ActiveRecord on a PostgreSQL database. The agent depends on `activerecord` and `pg`, so
there is nothing to add to the Gemfile, even in an app whose main datasource is not SQL. Nothing is loaded
and no connection is opened until the feature is configured.

## Turn it on

### Rails (forest_admin_rails)

```ruby
# config/initializers/forest_admin_rails.rb
ForestAdminRails.configure do |config|
  config.auth_secret = ENV['FOREST_AUTH_SECRET']
  config.env_secret  = ENV['FOREST_ENV_SECRET']

  config.audit_trail = {
    database: { # or an ActiveRecord URL: ENV['AUDIT_TRAIL_DATABASE_URL']
      adapter: 'postgresql', host: ENV['AUDIT_DB_HOST'], port: ENV['AUDIT_DB_PORT'],
      username: ENV['AUDIT_DB_USER'], password: ENV['AUDIT_DB_PASSWORD'], database: ENV['AUDIT_DB_NAME']
    }
  }
end
```

### Plain agent (no Rails)

```ruby
ForestAdminAgent::Builder::AgentFactory.instance.setup(
  auth_secret: ENV['FOREST_AUTH_SECRET'],
  env_secret: ENV['FOREST_ENV_SECRET'],
  # ...usual options...
  audit_trail: { database: ENV['AUDIT_TRAIL_DATABASE_URL'] }
)
```

| option       | description                                                                          |
| ------------ | ------------------------------------------------------------------------------------ |
| `database`   | ActiveRecord URL or config hash. **Setting it activates the audit trail.**           |
| `schema`     | Postgres schema holding the table (default `forest`; ignored on other adapters)      |
| `table_name` | default `audit_logs`                                                                 |
| `redact`     | `{ 'collection_name' => ['field', ...] }` — values masked while recording the change |
| `critical`   | default `false`. `true` refuses an operation the audit trail cannot record — see below |

`redact` takes the collection name the agent exposes, and the field names before `rename_field`: if `ssn` is
renamed to `socialNumber`, redact `ssn`. Only top-level fields can be redacted. A smart
action form uses the list of the action's collection, matched on the form field names.

A name which matches no field is reported by a warning when the agent starts, and nothing is masked for it.
The warning can be ignored when the name is the one of a smart action form field.

Fields are stored under their names before `rename_field`, and binary values in the format Forest displays.
The agent renames the fields when it serves the entries, so a rename covers the whole history. A field or a
collection removed from the agent (`remove_field`, `remove_collection`) is never stored, and the values of a
removed field are not served from older entries.

The store connects and migrates **at boot**, not on the first write: an audit database the agent cannot
reach stops it starting, rather than leaving it looking healthy while recording nothing. Every create /
update / delete performed through Forest then writes one row per record, and the **Historic** tab in the UI
reads from the same table.

## The write protocol, and `critical`

Every operation is recorded twice: a `pending` row **before** the write, confirmed `done` **after** it. One
code path either way, so `status` always means the same thing.

| `critical` | a pending row that cannot be written                                                       |
| ---------- | ------------------------------------------------------------------------------------------ |
| `false`    | is logged and dropped; the operation goes ahead unaudited (the default, today's behaviour)   |
| `true`     | **refuses the operation**. Nothing was written, so there is nothing to repair and no compensating write ever happens |

What this buys is **no unaudited write** — not that every row holds exact after-values. A row left `pending`
means the write may or may not have landed: that residue is evidence, and it is the point. Everything after
the pending insert stays best-effort in both modes, because by then the write has happened and raising would
report a failure for an operation that succeeded.

> **The guarantee is opt-in.** `critical` defaults to `false`, so on a default configuration a write can
> succeed with no audit row at all — an unreachable audit database costs rows, not writes. Configuring the
> database gets you a best-effort trail; `critical: true` is what makes "no unaudited write" true. The Node
> agent defaults the same way, so the two agree.

Consequences worth knowing:

- A write that turns out to change nothing has its pending row **discarded** rather than confirmed, so no-op
  updates leave no trace.
- A record the agent cannot read back after the write keeps its row **pending**. Confirming from the patch
  would claim values that may never have been written.
- A write nested inside another that fails and is rescued keeps its row **pending** too. Each snapshot is
  matched to its own operation by the object the hook decorator hands to both of its hooks, so the outer write
  settles its own rows rather than the failed inner one's. Where a customization replaced that object there is
  nothing to match on: with one operation in flight it still pairs, with several the rows stay pending rather
  than the wrong ones being marked done.
- One operation audits at most **1000** records — the same number as the Node agent's `MAX_SNAPSHOT_RECORDS`,
  so a bulk operation is not audited on one agent and truncated on the other. Under `critical: false` a wider
  selection is truncated, with `N records audited, M skipped` logged at `Warn`; a smart action over the cap is
  recorded as one row attached to no record. Under `critical: true` both are **refused**: auditing a subset
  while the operation touches every match is precisely the invariant that mode exists for.
- Pending rows stay visible in the history — they are evidence of an attempt, and `status` says so — but the
  state reconstruction ignores them, since undoing a change that may never have happened would invent a state
  the record was never in.

## Routes

All routes live under `/forest/_audit-trail`, are registered only when `audit_trail[:database]` is
set, and require read permission on the target collection (`can?(:read, collection)`).

### Record-history route

`GET /forest/_audit-trail/{collection}/{recordId}` returns the current page of history (newest first
by default) together with the filtered total:

```json
{ "data": [ /* current page rows */ ], "meta": { "count": 137 } }
```

`meta.count` is the number of rows matching the active filters (not the absolute total) and is independent of
the page. `meta.availableUsers` rides along **on the first fetch only** — the front keeps the list it saw —
and holds the distinct authors of the entries the current filters match, as `{ id, firstName, lastName,
email }`, whatever page was asked for. The identity comes from the rows themselves, so someone since renamed
or removed still reads as they were when they acted. Optional filters (all combine with `AND`; omit them for the full history):

| query param | format                           | effect                                          |
| ----------- | -------------------------------- | ----------------------------------------------- |
| `userIds`   | comma-separated integers `12,45` | keep only entries whose `user_id` is in the list |
| `operations` | comma-separated, from `create`, `update`, `delete`, `action`, `action_failed` | keep only entries recorded under one of them |
| `startDate` | `YYYY-MM-DD` or datetime (incl.) | keep entries from this lower bound onward       |
| `endDate`   | `YYYY-MM-DD` or datetime (incl.) | keep entries up to this upper bound             |
| `fields`    | comma-separated field names      | keep only entries whose diff touched one of them |
| `search`    | free text, trimmed               | keep only entries the term matches               |

`search` is matched case-insensitively, as a substring, against the action's name, the actor's first name,
last name and email, and the **keys and values of both value objects at any depth** — searching `Lyon` finds
`{"address": {"city": "Lyon"}}`, which is what only the agent can answer, since it is the only side holding
the recorded values. It is matched in SQL, not in memory, so it composes with pagination and `meta.count`
like every other filter.

It deliberately does **not** match `operation`, `correlationKey`, `recordId`, `collection`, `status` or
`timestamp`: machine identifiers nobody searches for, whose matches read as noise.

A field masked by `redact` never matches — neither by its `[redacted]` mask nor by the value it hid, which
was never recorded. A search must not confirm a value the trail refused to keep.

Nor one it withholds (see below). On a record gone for good under a caller's scope, `search` and `fields`
are matched against the values as served, never as captured — in SQL, which rows come back, `meta.count`
and `availableUsers` would each say whether a withheld value holds the term. The rows are read without those
two filters, in batches of 500 that each continue past the last row read, never at an offset, and bounded at
the instant the scan starts. They are matched and paged as they go, keeping only the page asked for. Only a
gone record's history pays that scan, and it is one record's history — the same rows the SQL search
would have scanned without an index. That holds too for a record deleted while the request was in flight: the second read
of the record decides the withholding, so the SQL-matched answer is discarded and the history scanned the
same way.

`fields` matches whole keys, never paths, so a name holding a dot (`address.city`) is quoted before it
reaches SQL. Both sides of the diff are searched, since a field the change added exists in `newValues`
only and one it removed in `previousValues` only. The JSON test is per adapter (Postgres, SQLite, MySQL /
MariaDB); on any other adapter the filter raises rather than silently returning everything.

`startDate` / `endDate` are read as **local wall-clock time** in the request `timezone` query param
(e.g. `Europe/Paris`, default `UTC`) and converted to a UTC instant before querying, so filtering
happens in SQL. Two shapes are accepted:

- **Bare day** `YYYY-MM-DD` — `startDate` snaps to `00:00:00.000`, `endDate` to `23:59:59.999`.
- **Datetime** `YYYY-MM-DD[T| ]HH:mm[:ss]` — `T` or space separator, seconds optional; when seconds
  are omitted `endDate` is completed to `:59.999` and `startDate` stays at `:00.000`.

Both bounds are **inclusive**. Defensive parsing: non-numeric `userIds` tokens are dropped
(`12,abc,45` → `12,45`), and a `startDate` / `endDate` matching no accepted format returns **HTTP
400** (`ValidationError`); an invalid `timezone` likewise returns **400**. An unrecognized
`operations` value returns **400** rather than being dropped: a silently ignored filter would hand back
unfiltered rows into a list the caller believes is filtered.

Pagination follows JSON:API: `page[number]` is 1-based (default `1`), `page[size]` defaults to `20`
and is capped at `100`; out-of-bound or non-numeric values fall back to the defaults rather than
erroring. Sorting follows JSON:API `sort` on `timestamp`: `sort=-timestamp` (or absent/unrecognized)
is newest first, `sort=timestamp` is oldest first. Ties on equal timestamps fall back to insertion
order (the auto-increment `id`), so paging is deterministic in either direction.

All routes serialize audit records the same way: top-level keys are camelCased — `id`, `recordId`, `userId`,
`userFirstName`, `userLastName`, `userEmail`, `actionName`, `status`, `correlationKey`, `previousValues`,
`newValues`. The row `id` is exposed because both agents order by `(timestamp, id)` and the front uses it as
the merge tiebreaker.

Inside the value objects: a record's column names pass through untouched, while an action answer's keys are
Forest's own and so are camelCase (`mimeType`, not `mime_type`) — the agent transforms them on write.

**A record whose primary key moved starts its history at the move**, as on the Node agent. An update that
moves a writable primary key files its row under the record's new id, and the rows written before stay under
the id they were true of; the history and state routes read the requested id only. Migration `002` drops the
`previous_record_id` column an earlier version kept for this.

A record that no longer exists keeps its history: only a record that still exists *outside* the
caller's permission scope is refused (404). Inspecting what was deleted is much of the point of an
audit trail, and the delete event itself is the last thing recorded.

Those rows still carry the column values captured while the record existed, and a scope that can no
longer be evaluated against the record is evaluated against the values instead: a `delete` row keeps
its `previousValues` only if they match the scope, a `create` row its `newValues`, and an `update`
row — whose two sides are a partial diff — is tested side by side, so each is kept only if its own
values match. Action rows hold a submitted form and a result summary, not column values, so they are
untouched. The row itself is always returned: what happened, by whom and when stays visible either way.

A snapshot only answers for the writable columns it captured, so a scope reaching for anything else — a
read-only column, a relation, a value stored redacted — is not evaluated against it at all and the values
are withheld: `nil` there is a missing answer, not a passing one, and a redacted value answers no better.
Primary keys are the exception: the packed id fills in whatever the snapshot cannot answer — a read-only key
it never captured, or a writable one the trail redacts — so a scope on the id still matches the record it
belongs to. It fills in only what is missing: where a side captured the key itself, that value is the one
that was true there. The row's id answers only for the side it was filed under, as on the Node agent: a
create, a delete, an update's new side. On an update's previous side it fills a key never captured (read-only,
so it cannot have moved) but not a redacted one (writable, so it may have), and that side is withheld from a
scope on a redacted key. A `pending` row is filed under the id the record had *before* the write, which may
not have landed, so its new side is given no id to fill from and answers with what it captured or not at all.

Neither failure this can meet is fatal, and each costs only what it actually broke. An id that stopped
decoding when the primary key changed shape costs the keys it would have filled and nothing more, so a scope
that never asks about the id is still answered from the columns the row captured. A column captured as `nil`
that an ordered operator cannot compare withholds that row. Uncaught, either would have failed the whole
page, and only for the callers a scope applies to, since an unscoped caller never reaches this test. Both
are logged, and the row keeps its operation, author and timestamp. This is also
what makes an update's partial diff safe to test: a diff that never carried the scoped column answers for
neither side, so both are withheld.

A captured `nil` is tested the way the database tests a `NULL`: a negated comparison (`!=`, not in, does not
contain) never matches it. In memory `status != 'private'` holds for a nil status, while the scoped read that
guarded the live record left that record out, so without this a record the caller could never read alive
would become readable once deleted. A scope that asks for the nil itself (`status` is missing) still matches
it. On a datasource whose own `!=` keeps a NULL (Mongo's `$ne`), this is stricter than the live read, never
looser.

The record is read twice, and **the values are withheld if either read found it gone**. The first read
refuses a record that exists outside the caller's scope without touching the audit database, and it is the
only one that saw the record as it was while the rows were being chosen. The second, once the rows are in
hand, is the only one that can see a record deleted since — which would otherwise have answered "present and
in scope" for rows that already carry its delete.

Neither answer cancels the other, because an id outlives the record that held it. A record that took a freed
id between the two reads answers for itself and not for the life whose rows these are: if this caller cannot
read it, that is a **404**, the same as for a request starting a moment later; if they can, the earlier
life's values stay withheld all the same. The second read is skipped when no scope is in effect, and on the
correlation routes when the answer holds no rows.

**An id freed and taken since has two lives.** Where the delete and the recreation both happened *before*
the request, both reads see the live record, and a live record in the caller's scope says nothing about the
rows filed under its id before it took the id: they are an earlier record's. The boundary is the id's latest
confirmed `delete` (the earlier record's last row) or `create` (the current record's first), whichever is
later; the `create` covers an id freed with no confirmed `delete`, by a primary-key move or a delete that was
never confirmed. A `pending` row marks no boundary, since it may never have landed. The rows before the
boundary go through the same withholding as a record gone for good — on the history route (with `search` and
`fields` matched against the served values, so the count and the authors cannot leak them either), on the
correlation routes, and on `/state`, whose reconstruction at an instant **strictly before** the boundary is
tested against the scope: at the boundary's own instant the state already includes a replacement `create`
sharing it. The lookup runs only for a scoped caller on a live record. Same rule as the Node agent.

**Every route that serves captured values applies this**, since a rule only one of them applies is one
lookup away from being no rule at all. The two correlation routes withhold row by row exactly as the history
route does. `/state` is nothing but those values reassembled, so the reconstruction is tested as a whole and
`data` is `null` when it fails — including when the scope asks about something the reconstruction cannot
answer. One difference there: a reconstruction can sit on the far side of a primary-key move the route cannot
see, so the requested id does not fill in a key the trail redacted, only one that was never captured at all
(read-only, so it cannot have moved). All of them take the second read of the record too, and skip it when
there is nothing to withhold — no scope in effect, or no rows in the answer.

### State route

`GET /forest/_audit-trail/{collection}/{recordId}/state?timestamp=…` returns the record as it stood at
that instant, rebuilt by taking the record as it stands now and undoing every entry recorded **strictly
after** the timestamp — an entry stamped exactly at it counts as part of that state:

```json
{ "data": { "status": "paid", "address": { "city": "Paris" } } }
```

`timestamp` accepts an ISO-8601 instant, or the same wall-clock forms as the filters above read in the
request `timezone`; it is required (**400** otherwise). `data` is `null` when the record did not exist at
that instant — either created later, or deleted and never recreated — and when the reconstruction of a gone
record falls outside the caller's scope.

Walking back stops being able to help where the trail stops: only audited (writable) columns are
reconstructed, and a `create` means the record did not exist before it, while a `delete` restores the whole
row it recorded and the walk carries on into any earlier life of the same id.

### Timeline route

`GET /forest/_audit-trail` is the project-level timeline: the audit rows of every collection the caller can
read, in one walk, for the project's Activity Logs page. It mirrors the Node agent's route, and the capability
payload announces it as `canUseAuditTrailTimeline` and `canSortAuditTrailTimeline`, both true wherever the
trail is configured.

```json
{ "data": [...], "meta": { "cursor": { "before": "2026-01-02T03:04:05.000Z", "excludeIds": [42] },
                           "availableUsers": [...] } }
```

- Values follow the per-record history's rule: a caller who can read a collection reads its rows' values,
  whatever their permission level. Who may open the page at all is the team's Activity Logs setting, enforced
  by Forest, not by the agent.
- A collection the caller sees only through a record-level scope is left out entirely: a scope cannot be
  evaluated across the whole timeline, and a row alone would say that a record they cannot read was touched.
- `sort=timestamp` walks oldest first; anything else newest first. Ties follow `id` in the same direction.
- Paged by cursor, not page number, since the front merges this walk with the activity logs and no count spans
  both. `before` (newest first) or `after` (oldest first) is an **inclusive** ISO instant, and `excludeIds`
  drops the rows already served at it; the other direction's bound is ignored, and a bound that is not an ISO
  instant is a **400**. The bound and the date filter on its side combine, the tighter winning. `meta.cursor`
  is `null` on the last page, and when the walk would not progress.
- `page[size]` as on the history route. `userIds`, `operations`, `startDate`, `endDate`, `timezone` and
  `search` as on the history route; no `fields`, since a column name means nothing across collections.
- `meta.availableUsers` on the first page only (neither `before` nor `after`): the distinct authors the
  filters match across the readable collections. Later pages omit the key.

### Correlation route

`GET /forest/_audit-trail/correlation/{correlationKey}` returns `{ "data": [...] }` — the
operation(s) recorded under one `correlation_key` for a single record (usually one), oldest first, or
an empty array if none. Scoped through query params; same auth and gating as above.

| query param  | required | effect                                                       |
| ------------ | -------- | ------------------------------------------------------------ |
| `collection` | yes      | collection the record belongs to (also the permission scope) |
| `recordId`   | yes      | packed record id to scope the lookup                         |

A missing `collection` or `recordId` returns **HTTP 400** (`ValidationError`).

### Batch correlation route

`GET /forest/_audit-trail/correlations` returns `{ "data": [...] }` — a **flat** list of every record
whose `correlation_key` is in `correlationKeys`, scoped to one record (the client groups by
`correlation_key`). Same auth and gating; empty array when nothing matches.

| query param       | required | effect                                                       |
| ----------------- | -------- | ------------------------------------------------------------ |
| `correlationKeys` | yes\*    | comma-separated keys; blank tokens are dropped               |
| `collection`      | yes      | collection the record belongs to (also the permission scope) |
| `recordId`        | yes      | packed record id to scope the lookup                         |

\* To dodge any URL length limit, the same path also accepts **`POST`** with a JSON body
`{ "correlationKeys": [...], "collection": "...", "recordId": "..." }` (the body array takes
precedence over the query param). An empty/absent key list returns `{ "data": [] }` without hitting
the store. A missing `collection` or `recordId` returns **HTTP 400** (`ValidationError`).

## Smart actions

Writes a smart action makes through Forest (`context.collection` or `context.datasource.get_collection(...)`
`create` / `update` / `delete`) are audited like any other write, under the same `correlationKey` as the
action: the audit hooks sit on an internal layer below smart actions. Writes that bypass Forest (raw SQL, a
direct ActiveRecord call, an external API) only show up through the action row below.

### Recording a change made outside Forest

When a smart action changes data through an API rather than through Forest, no hook sees the change. The
action declares it with `context.audit_trail.record`, once per impacted record:

```ruby
collection.add_action(
  'Suspend',
  BaseAction.new(scope: ActionScope::SINGLE) do |context, result_builder|
    before = context.get_record(%w[id status limit])
    account = api.suspend_account(before['id'])

    context.audit_trail.record(
      collection: 'accounts',
      record_id: before['id'],
      before: before.slice('id', 'status', 'limit'),
      after: { 'id' => account.id, 'status' => account.status, 'limit' => account.limit }
    )

    result_builder.success(message: 'Account suspended')
  end
)
```

| argument     | description                                                                    |
| ------------ | ------------------------------------------------------------------------------ |
| `collection` | collection whose history gets the entry; not necessarily the one of the action |
| `record_id`  | primary key, as an array in the order of the key columns when it is composite  |
| `before`     | state before the change, `nil` when the change created the record              |
| `after`      | state after the change, `nil` when the change deleted the record               |

The agent computes the diff, applies `redact`, and fills in the user and the correlation key, so the entry is
grouped with the action that made it. Use the same field names as in the rest of the action, the names before
`rename_field`, as strings or symbols.

- **Don't call it for a write made through `context.collection` or `context.datasource`**: that write is
  already audited, and the change would be stored twice.
- **`nil` means that the record did not exist.** An API which answers `nil` by mistake is recorded as a
  deletion: check its answer first.
- **Give the same fields on both sides.** A field missing on one side of an update is ignored with a warning,
  as it can't be told apart from a field really added or removed.
- **Give the values in the same format on both sides**, and binary ids in the format Forest displays: values
  are stored as given. They are compared as they are: `'2026-01-01'` and a `Date` are a change.
- Fields which are not columns of the collection are ignored with a warning. A collection the agent does not
  expose is recorded as given, with a warning.
- **Give the whole record when it is created or deleted**: the state route rebuilds the record from that
  entry, so a field left out is missing from its past states.
- Nothing is stored when no field changed.
- **It is best effort, even with `critical: true`**: the change already happened, so a failure is logged and
  the action goes on. Without the audit trail configured, the call only logs a warning.

### The action itself

Running a smart action writes one row per selected record, in the same table:

| column           | value                                                                      |
| ---------------- | -------------------------------------------------------------------------- |
| `operation`      | `action` when it went through, `action_failed` when it raised or answered with an `Error` result |
| `previousValues` | the submitted form values (redacted with the same `redact` config)          |
| `newValues`      | what the action answered — an allowlist of the result: `type`, `message`, `name`, `mimeType`, `method`, `url`, `path`. Empty when it raised |
| `recordId`       | each selected record — empty for a global action or a select-all selection  |

The two value columns carry what went in and what came back, rather than a record's before and after. A
result also holds the file's contents, a webhook's body and headers, and arbitrary response headers: file
bytes have no business in an audit table and the other two routinely hold credentials, so the stored answer
is an allowlist — a field added to a result later is not recorded until someone decides it should be. `html`
is left out too, being operator-facing markup the message already summarises.

Because these are the same columns the field filter searches, filtering by a field named like a result key
(`message`, `type`) also matches action rows.

**Which** action ran is not stored: the Forest activity logs already record it, and
`correlationKey` is the join between the two.

A **global** action targets no record, and a **select-all** selection only tells the agent which ids were
*excluded*, so naming the targets would mean querying the whole selection: those runs are recorded once,
attached to no record.

Recording follows the same policy as a write: the row goes in before the action runs, so under
`critical: false` a failing audit database logs an error and the action goes ahead, while under
`critical: true` it refuses the run — nothing has happened yet, so there is nothing to repair. Everything
after that point, the answer included, is best-effort either way.

**A row attached to no record is not readable through any route today.** Every history route is scoped to a
record id, and the correlation routes reject an empty one, so global and over-cap action runs are recorded but
cannot be fetched. They are evidence in the table rather than something the UI can show — reaching them needs
a collection-level endpoint that does not exist yet.

The targeted records are read back through the caller's own filter rather than taken from the request: the ids
a client sends are a claim, and in a compliance record asserting that an operator acted on a record their
scope excludes is worse than a missing row.

`url` and `path` are sanitised before storage — credentials in the userinfo and anything in a query string or
fragment come off, since either can carry a signed one-time token that would otherwise sit permanently in the
one table nobody deletes from.

> **What an action changes is only audited when it goes through Forest.** `context.collection.update(...)`
> passes through the same hooks as any other write, so it produces the usual field-level rows sharing the
> action's `correlationKey`. A direct ORM write (`Customer.find(id).update!(...)`) is invisible to the
> agent, so nothing is recorded for it beyond the invocation row above.

## What gets stored

`forest.audit_logs`, one row per audited change:

| column            | description                                                 |
| ----------------- | ----------------------------------------------------------- |
| `id`              | auto-increment primary key, exposed in the payload           |
| `status`          | `pending` before the write, `done` once confirmed            |
| `timestamp`       | when the change happened                                    |
| `operation`       | `create` / `update` / `delete`                              |
| `collection`      | audited collection name                                     |
| `record_id`       | packed record id (primary keys joined by `\|`), TEXT and nullable — a create's pending row has none yet, and a composite id outgrows a varchar |
| `user_id`         | the Forest user who made the change                         |
| `user_first_name`, `user_last_name`, `user_email` | denormalised from the caller at write time: who acted then, not whoever holds that id today |
| `action_name`     | smart-action rows only                                       |
| `correlation_key` | per-request id; groups every change made within one request. Empty for a write outside any request — inventing one would make the row look like a single-row request of its own |
| `previous_values` | values before the change (JSON)                             |
| `new_values`      | values after the change (JSON)                              |

`previous_values` / `new_values` store **only the parts that actually changed**: nested hashes and
arrays of hashes are diffed structurally, so a single sub-field change records just that leaf. Only
writable columns are audited — read-only, computed and DB-managed fields are never written by Forest.

The `correlation_key` is the agent's per-request id (`caller.request_id`), generated by the agent and echoed
back to the client in the `X-Forest-Correlation-Id` response header — so every change made in one request
shares a key, and the caller can tie it to its own activity log.

Outside Rails, mount `ForestAdminAgent::Http::CorrelationIdMiddleware` yourself: it resets the id at the start
of each request, and without it a pooled thread would hand its previous request's key to the next one.

The capture layer registers its **after** hooks ahead of any other customization's (`prepend: true`,
since `execute_after` stops at the first exception, and by then the write has already happened) and its
**before** hooks after them, so the snapshot sees the filter and patch everyone else has had their say on.

## Concurrent writes to one record

The before/after values are captured around the write, not inside it: the customizer hooks bracket the
write as separate calls, and the data layer deliberately exposes no lock or transaction primitive since
it spans ActiveRecord, Mongoid, HTTP APIs and more.

So when two writes race on the same record, both snapshot the same state and the one that lands second
records a `previousValues` that had already been overwritten. `newValues` is always exact — it is the
patch that was written — and no row is ever lost; only the prior state of an overlapping write can be
stale. Exact before-images under concurrency need the database itself (triggers, or CDC), not an agent
hook.

## Schema migrations & concurrency

The table is created and evolved through an ordered, append-only migration list, tracked in a companion table
named after the audited one — `forest.audit_logs_migration` beside `forest.audit_logs`. One tracker per audited
table, so two stores configured with different `table_name`s each keep their own schema history rather than
reading the other's as done.

On Postgres the migrations run inside a transaction-scoped advisory lock, so several agents booting at once
apply them one after another; the schema is created (and committed, idempotently) first, since the lock cannot
cover a schema that does not exist yet.
