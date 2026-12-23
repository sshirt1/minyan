# Minyan sign-up

One page where people confirm they can make today's 12:35 p.m. minyan. Ten are needed by 11:30 a.m. Central, with a final call at 11:45.

- `index.html` is the whole site, served by GitHub Pages.
- `database.sql`, then `database-2-days.sql`, set up the database.
- Responses are kept in Supabase, in their own `minyan` schema. The page can only call `minyan_today`, `minyan_join` and `minyan_leave`.
- It runs Monday through Thursday, except the dates in the `minyan.days_off` table.
- The list resets at midnight Central and earlier days are deleted.
- The result is fixed at 11:45. If there were fewer than 10, sign-up closes. If there were 10 or more, people can still join or cancel.
