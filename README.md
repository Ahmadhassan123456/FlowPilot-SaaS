# FlowPilot V2 — Premium Business Suite

Independent from PizzaWala. Eight live Supabase-backed modules: Overview, Contacts, Jobs, Expenses, Leads, Products, Invoices, Tasks. Includes CSV exports, invoice print-to-PDF, business onboarding, authentication and RLS-backed owner isolation.

## Start on Windows

1. Open the inner `flowpilot` directory in VS Code.
2. Copy `.env.example` to `.env`.
3. In Supabase Dashboard → FlowPilot project → Project Settings / API Keys, copy the **publishable** (or legacy anon) key into `VITE_SUPABASE_ANON_KEY`. Never use service-role or secret keys in frontend.
4. Run `npm install`, then `npm run dev`.
5. Open the displayed localhost URL. Sign up, verify email if requested, create workspace, and test the modules.

## Current scope and limitations

This is a working owner-only MVP, not a production-ready universal ERP. Invoices are single-amount printable records (not line-item accounting). Products are manually tracked (no automatic stock movements). Leads/tasks are basic pipelines, no notifications. No Whop payments, subscription gating, staff roles, or automated billing yet. The landing page contains illustrative mock metrics and sample pricing: these are not live customer metrics or validated commercial offers.

## Security

All eight tables have owner-based RLS enabled in the FlowPilot Supabase project. Never put service-role keys in the client. For team collaboration, a new membership-based access model and policies must be designed first.

## Build

`npm run build`


## V3 additions
- Reports: real-time operational summary and downloadable CSV (not formal accounting).
- Settings: toggle visible business modules, saved to organizations.enabled_modules in Supabase.
- Apply the FlowPilot V3 migration in the connected project before running this version.
- Module visibility is a UX preference, not a security boundary. RLS remains enforced by the backend.
