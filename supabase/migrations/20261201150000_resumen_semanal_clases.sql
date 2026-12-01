create table if not exists public.weekly_class_summaries (
  week_start date primary key,
  scheduled_classes integer not null,
  pending_classes integer not null,
  prepared_at timestamptz not null default now(),
  sent_at timestamptz
);

alter table public.weekly_class_summaries enable row level security;
revoke all on public.weekly_class_summaries from anon, authenticated;
grant select, update(sent_at) on public.weekly_class_summaries to service_role;

-- Guarda un único conteo por semana antes de llamar a Resend. Los reintentos
-- conservan el contenido y quedan dentro de la ventana de idempotencia de Resend.
create or replace function public.prepare_weekly_class_summary(p_current timestamptz default now())
returns table (week_start date, scheduled_classes integer, pending_classes integer)
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  local_day date := timezone('America/Costa_Rica', p_current)::date;
  monday date := date_trunc('week', local_day::timestamp)::date;
begin
  if local_day <> monday then return; end if;

  insert into public.weekly_class_summaries as w (week_start, scheduled_classes, pending_classes, prepared_at)
  select monday,
    (select count(distinct (b.class_type, b.starts_at))::int from public.bookings b
      where b.status = 'reservada'
        and b.starts_at >= (monday::timestamp at time zone 'America/Costa_Rica')
        and b.starts_at < ((monday + 7)::timestamp at time zone 'America/Costa_Rica')),
    (select count(distinct b.rain_group)::int from public.bookings b where b.status = 'por reprogramar'),
    p_current
  on conflict on constraint weekly_class_summaries_pkey do nothing;

  return query
    select w.week_start, w.scheduled_classes, w.pending_classes
    from public.weekly_class_summaries w
    where w.week_start = monday and w.sent_at is null
      and w.prepared_at > p_current - interval '23 hours'
      and (w.scheduled_classes > 0 or w.pending_classes > 0);
end $$;

revoke execute on function public.prepare_weekly_class_summary(timestamptz) from public, anon, authenticated;
grant execute on function public.prepare_weekly_class_summary(timestamptz) to service_role;
