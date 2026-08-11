# Fish Management

Fish Management is a multilingual operations platform for managing fish-trade transactions, receipts, users, balances, and audit workflows.

## Local setup

1. Install Node.js 22.12 or newer.
2. For an empty Supabase project, run `supabase_schema.sql` once. If the old v2
   schema is already installed, run `supabase_upgrade_from_v2.sql` once instead.
   Never run both files on the same database.
3. Copy `.env.example` to `.env` and add the required Supabase values.
4. Run `npm install`.
5. Run `npm run dev`.

For the complete Sorani setup guide, see [GUIDE.md](GUIDE.md).

## Validation

```bash
npm test
npm run verify:schema
npm run build
npm run verify:brand
npm run verify:share
npm run verify:search
npm run verify:production
```

Secrets must stay in `.env` or deployment environment variables and must never be committed.
