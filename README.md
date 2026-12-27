# Clubs API
[![CI](https://hackatime-badge.hackclub.com/U07UV4R2G4T/clubapi)](https://hackatime.hackclub.com)

API For interacting with clubs data. Written in Lua using the [Astra](https://astra.arkforge.net/) web framework

API Documentation: https://clubapi.hackclub.com

If you need a API key for a Hack Club sponsored project, email wally@hackclub.com or dm [@wbs](https://hackclub.enterprise.slack.com/team/U09AYT4B1JB) on the [Hack Club Slack](https://hackclub.com/slack/)

## Setup

Requirements: [Astra](https://astra.arkforge.net/), Git 

```bash
git clone https://github.com/hackclub/clubapi
cp example.env .env # then fill out the .env
astra run server.lua
```

## Dashboard

The dashboard lives at `/dashboard`, with a page per tab (`/dashboard/keys`, `/dashboard/programs`, `/dashboard/people` and so on); `/admin` redirects there. Sign-in uses [Hack Club Auth](https://auth.hackclub.com), and only people a superadmin has added can get in. Everyone has one of four roles:

| | superadmin | auditor | admin | keyholder |
| --- | --- | --- | --- | --- |
| Sees keys and their request activity | all | all | their own | their own |
| Sees who's on the People tab, and the audit log | yes | yes | no | no |
| Sees programs, their coin entries (and the CSV export) and the coins connection status | yes | yes | no | no |
| Creates keys | any perms, any owner | `read` or `write`, owned by them | `read` or `write`, owned by them | no |
| Rotates, renames, deletes, changes perms | any key | their own keys | their own keys | no |
| Sees a full key | at create/rotate, and can reveal any key later (audit-logged) | once, at create/rotate | once, at create/rotate | never |
| Reassigns keys, manages people, adds or changes programs and their keys, marks coins paid, "view as" | yes | no | no | no |
| Adds superadmins | yes | no | no | no |

- **Auditors** are admins who can also look at everything: every key's name, owner and activity, every program and its coin entries, everyone on the People tab and the audit log. They can't change anything that isn't theirs.
- Auditors, admins and keyholders only ever see the first few characters of an existing key. A keyholder's keys are created and assigned to them by a superadmin.
- **Superadmins** can add other superadmins, or promote someone, from the People tab. Nobody can demote or remove a superadmin, or remove their emails, from the dashboard.
- A superadmin can "view as" anyone to see the dashboard with that person's role. Viewing as themselves shows the admin view.
- **Emails:** each person can have several emails, and signing in with any of them is the same account.
- **Audit log:** every change made on the dashboard, except sign-ins.
- The roles and what each may do live in one table, `CAPABILITIES` in [utils/admin.lua](utils/admin.lua). Routes check it with `admin.can()` and the dashboard renders from the same table.

`admin` keys can only be created on the dashboard; `POST /key/create` only creates `read` and `write` keys.

Upgrading from the single `is_superadmin` flag happens automatically on startup: the superadmin stays the superadmin and everyone else becomes an admin, so everyone keeps exactly what they could do before. Switch anyone who should only look at their keys to keyholder from the People tab. The old `is_superadmin` column is kept in sync for one release so a rollback still works; a later release drops it.

### Setup

1. Create an app at https://auth.hackclub.com/developer/apps with the redirect URI `<PUBLIC_URL>/admin/callback` (for production, `https://clubapi.hackclub.com/admin/callback`) and the `openid` and `email` scopes.
2. Set these environment variables:

| Variable | Description |
| --- | --- |
| `HCA_CLIENT_ID` | Client ID of the Hack Club Auth app |
| `HCA_CLIENT_SECRET` | Client secret of the Hack Club Auth app |
| `PUBLIC_URL` | Public base URL of the API, used to build the redirect URI |
| `REQUEST_LOG_RETENTION_DAYS` | How long request history is kept (default `90`) |
| `DATABASE_POOL_SIZE` | How many database queries can run at once, one connection each (default `5`) |

3. Create the first superadmin once. The emails are only passed to this one command and aren't stored in config:

```bash
SUPERADMIN_NAME="Your Name" SUPERADMIN_EMAILS="you@hackclub.com,you@example.com" astra run scripts/superadmin.lua
```

On Orchard, run it inside the app's pod. Running it again adds the given emails to the first superadmin, which is also how to recover access. Add more superadmins from the People tab. Database tables are created automatically on startup.

### Testing locally

The dashboard only uses Postgres, so it can be tried without Airtable or Hack Club Auth:

```bash
# .env: DATABASE_URL pointing at a local database, PUBLIC_URL=http://localhost:3000, ADMIN_DEV_LOGIN=1
astra run scripts/seed.lua   # a superadmin, an auditor, two admins, two keyholders, 13 keys, 2 coin programs, fake requests and audit rows
astra run server.lua         # then open http://localhost:3000/admin/dev-login
```

`/admin/dev-login` signs in as any existing person with no password. It only exists when `ADMIN_DEV_LOGIN=1` **and** `PUBLIC_URL` is `localhost`, `127.0.0.1` or `[::1]` **and** `DATABASE_URL` points at one of those hosts (with no `host`, `hostaddr` or `service` parameter); anywhere else the route isn't registered. It also refuses connections that don't come from this machine. Never set the flag on a deployed instance. The seed script refuses to run unless `DATABASE_URL` and `PUBLIC_URL` are both local by the same rules, and won't touch a database that already has people in it unless you pass `SEED_RESET=1`, which wipes the admin tables first.

## Program coins

Hack Club programs can award club coins to clubs, and take back coins they awarded by mistake, through `/coins/*` (documented in the API docs). The coins land in the club's balance on the [Clubs platform](https://clubs.hackclub.com), which writes them to its coin ledger and tells the club's leaders.

- **Keys:** a program gets a `coins` key only after its HQ point of contact has approved it. Only superadmins create, rotate or delete coins keys, from the **Programs** tab. A coins key awards and revokes for its own program only. When creating it you can also give it `read` or `write` access to the rest of the API; without that it can't call any other endpoint.
- **Revokes** are capped at what the program gave that club (net), and refused with `coins_spent` if the club has already spent the coins.
- **Payments:** each program's HCB org pays Clubs back for the coins it awards. Every award and revoke is a row on the program's page, owed until it's ticked as paid. Revokes are negative rows, so a revoke of coins already paid for shows as a credit. Tracking only: owing never blocks a program.
- **Record:** clubapi saves each entry once the platform confirms it, and every 10 minutes reads each program's new entries from the platform, so an entry whose answer was lost still shows up.

### Setup

| Variable | Description |
| --- | --- |
| `PLATFORM_API_TOKEN` | The shared secret, same value as the platform's `CLUBAPI_TOKEN`, at least 32 characters. Without it every `/coins/*` call answers `503 coins_unavailable`. |
| `PLATFORM_API_URL` | Only if the platform isn't at `https://clubs.hackclub.com` |

The **Coins** card on the Overview tab shows whether the secret works and the last error, and has a **Test connection** button. To rotate the secret: set the new value as `CLUBAPI_TOKEN_NEXT` on the platform and redeploy it, switch `PLATFORM_API_TOKEN` to it and redeploy clubapi, then move it to `CLUBAPI_TOKEN`, clear `CLUBAPI_TOKEN_NEXT` and redeploy the platform.

### Adding a program

1. The program's HQ POC approves it.
2. On the **Programs** tab, add it with its display name (shown to leaders), slug, the approving POC, the approval date (today unless you change it) and its manager (add them on the People tab first, as a keyholder).
3. Open the program and create its key, with extra `read` or `write` access if the program needs it. It's shown once and assigned to the manager, who sees its requests in the request log.
4. The manager builds against `/coins/*`; `dry_run` checks a request without moving coins.
