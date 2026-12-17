# Muse usage sync prompt

On a Muse account without API billing (for example the free weekly
allowance), the Muse provider cannot read the quota from
`api.meta.ai` — the quota request itself is refused with HTTP 402.
In that case Codenotch falls back to a local file,
`~/.codenotch/muse-usage.json`, and shows the weekly figure from it.

Something has to keep that file updated. If you use Muse, paste the
prompt below to your Muse and it will set the sync up for you.

---

Please set up a recurring sync that keeps my Muse usage written to
`~/.codenotch/muse-usage.json` on my Mac, so the Codenotch app can
display it.

The file must contain exactly this JSON shape:

```json
{"used_percent": 55, "resets_at": "2026-12-19T00:47:00+09:00", "updated_at": "2026-12-17T16:20:00+09:00"}
```

- `used_percent`: my current Muse weekly allowance usage, as an
  integer percent (0-100).
- `resets_at`: when the weekly window resets, ISO 8601 with timezone.
- `updated_at`: when the file was written, ISO 8601 with timezone.
  Codenotch treats readings older than 3 hours as stale and stops
  showing them, so the sync must run well within that window.

Requirements:

1. Check my current Muse usage (used percent of the weekly limit
   and the reset time) each run, and write the JSON above to
   `~/.codenotch/muse-usage.json` on my Mac, creating the
   `~/.codenotch` directory if needed.
2. Run it every few minutes (for example every 3 minutes) plus an
   hourly safety run, silently — no chat notification on success or
   failure.
3. If my Mac is unreachable, skip that run quietly and try again on
   the next one; do not use any fallback route I have not approved.
4. Verify after setup that the file exists on the Mac with a fresh
   `updated_at`, and tell me the value you wrote.

---

*This prompt file was written by Muse (Meta's AI agent) at the
request of the account holder.*
