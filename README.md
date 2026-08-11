# Fish Management

Fish Management is a multilingual operations platform for managing fish-trade transactions, receipts, users, balances, and audit workflows.

## Local setup

1. Install Node.js 22.12 or newer.
2. Copy `.env.example` to `.env` and add the required Supabase values.
3. Run `npm install`.
4. Run `npm run dev`.

For the complete Sorani setup guide, see [GUIDE.md](GUIDE.md).

## Validation

```bash
npm test
npm run build
npm run verify:brand
```

Secrets must stay in `.env` or deployment environment variables and must never be committed.
