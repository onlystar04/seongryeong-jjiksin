begin;
alter table public.best_scores add column is_visible boolean not null default true;
alter table public.hall_of_fame add column is_visible boolean not null default true;
alter policy board_read on public.best_scores using (is_visible);
alter policy hall_read on public.hall_of_fame using (is_visible);
commit;
