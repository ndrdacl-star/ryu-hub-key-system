# VYRE HUB

A separate storefront and account portal for VYRE HUB. This folder is intentionally isolated from the existing RYU key-system files.

## Current status

- [x] Responsive crimson/black storefront
- [x] Permanent-key product presentation
- [x] Discord sign-in entry point (backend route not yet configured)
- [x] Community CTA placeholder
- [x] Checkout state clearly marked as not configured
- [ ] Discord OAuth backend and secure session cookies
- [ ] Database schema for users, products, orders, and entitlements
- [ ] Payment-provider adapter and signed webhook verification
- [ ] Permanent-key issuance after verified payment
- [ ] Customer account dashboard and admin console
- [ ] Production domain, Discord invite, and provider credentials

## Important safety behavior

The storefront does not accept card/payment details or issue keys. Do not treat a browser redirect or a client-side success message as proof of payment. The backend must verify the provider's signed webhook, amount, currency, order reference, and successful/settled status before issuing an entitlement. Store provider secrets only as Cloudflare Worker secrets.

## Suggested architecture

- Cloudflare Pages: static storefront in this directory
- Cloudflare Worker: Discord OAuth callback, sessions, account APIs, checkout creation, signed webhook receiver, admin APIs
- Cloudflare D1: users, products, orders, entitlements, audit events
- Discord OAuth2: account identity; validate state and PKCE/state binding, use secure HttpOnly cookies, and never expose the client secret
- Payment adapter: provider-specific implementation behind a common interface; provider is intentionally unselected until its exact name is supplied

## Required configuration before launch

1. Discord application client ID and client secret, plus exact OAuth redirect URL.
2. Discord server invite URL.
3. Payment provider name and its merchant credentials/webhook signing secret.
4. Product names, prices, currency, and refund/transfer policy.
5. Production domain.

## Deployment

Configure Cloudflare Pages to use this repository with the build output directory set to `vyre-hub` and no build command for the static preview. Do not point the existing key-system Worker at this directory. Configure the OAuth and API Worker separately, then set the frontend API base URL and routes before enabling login or checkout.
