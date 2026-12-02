begin;

-- An unknown one-off price is NULL; zero remains a valid, explicit price.
-- Existing services, class snapshots and monetary values are untouched.
alter table public.services alter column price_amount drop not null;
alter table public.classes alter column price_amount drop not null;

notify pgrst, 'reload schema';
commit;
