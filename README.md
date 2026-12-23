# Minyan sign-up

One page where people confirm they can make today's minyan. Ten are needed by 11:30 a.m. Central.

- `index.html` is the whole site, served by GitHub Pages.
- `database.sql` sets up the database.
- Responses are kept in Supabase, in their own `minyan` schema. The page can only call `minyan_today`, `minyan_join` and `minyan_leave`.
- The list resets at midnight Central and earlier days are deleted.
- The result is fixed at 11:30. If there were fewer than 10, sign-up closes. If there were 10 or more, people can still join or cancel.
