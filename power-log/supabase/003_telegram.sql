-- 003: Telegram alerts sent by Supabase itself, so they arrive even while Home Assistant is down.
--
-- After every batch an ESP delivers, the latest derived 'mains' state and 'generator' state
-- are compared with what was last announced. A change sends one message via pg_net
-- (asynchronous HTTP, does not slow the ESP's request). Events that arrive late are
-- announced with the time they happened.
--
-- Before running: replace :TELEGRAM_BOT_TOKEN below with the bot token from @BotFather,
-- replace :TELEGRAM_CHAT_ID with the chat to post to (a group ID starts with -), and add the bot
-- to that group. Safe to run more than once.

create extension if not exists pg_net;

alter table powerlog.config add column if not exists tg_token   text;
alter table powerlog.config add column if not exists tg_chat_id text;
update powerlog.config
   set tg_token = ':TELEGRAM_BOT_TOKEN', tg_chat_id = ':TELEGRAM_CHAT_ID'
 where id = 1;

-- What was last announced per source, so each change is sent once.
create table if not exists powerlog.notify_state (
  source     text primary key,
  is_on      boolean     not null,
  since      timestamptz not null,
  updated_at timestamptz not null default now()
);
alter table powerlog.notify_state enable row level security;
drop policy if exists ha_read on powerlog.notify_state;
create policy ha_read on powerlog.notify_state for select to ha_reader using (true);
grant select on powerlog.notify_state to ha_reader;

-- Start from the current state without announcing it.
insert into powerlog.notify_state (source, is_on, since)
select source, is_on, since from powerlog.current_state
where source in ('mains', 'generator')
on conflict (source) do nothing;

-- Format a duration in seconds as "1h 05m" / "12m" / "40s".
create or replace function powerlog.fmt_duration(secs double precision)
returns text language sql immutable as $$
  select case
    when secs >= 3600 then floor(secs / 3600)::int || 'h ' || lpad((floor(secs / 60)::int % 60)::text, 2, '0') || 'm'
    when secs >= 60   then floor(secs / 60)::int || 'm'
    else greatest(round(secs), 0)::int || 's'
  end
$$;

create or replace function powerlog.send_telegram(msg text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  cfg record;
begin
  select tg_token, tg_chat_id into cfg from powerlog.config where id = 1;
  if cfg.tg_token is null or cfg.tg_token like ':%' or cfg.tg_chat_id is null or cfg.tg_chat_id like ':%' then
    return;  -- not configured
  end if;
  perform net.http_post(
    url     := 'https://api.telegram.org/bot' || cfg.tg_token || '/sendMessage',
    body    := jsonb_build_object('chat_id', cfg.tg_chat_id, 'text', msg),
    headers := '{"Content-Type": "application/json"}'::jsonb
  );
end
$$;

create or replace function powerlog.notify_changes()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  cur   record;
  prev  record;
  msg   text;
  at    text;
  late  text;
  today record;
begin
  for cur in
    select source, is_on, since from powerlog.current_state
    where source in ('mains', 'generator')
    order by source desc  -- mains first: power back, then generator stopped
  loop
    select * into prev from powerlog.notify_state where source = cur.source;
    if prev is null then
      insert into powerlog.notify_state (source, is_on, since) values (cur.source, cur.is_on, cur.since);
      continue;
    end if;
    if prev.is_on = cur.is_on then
      continue;
    end if;

    at   := to_char(cur.since at time zone 'Asia/Kolkata', 'HH24:MI');
    late := case when now() - cur.since > interval '2 minutes'
                 then ' (reported late, ' || powerlog.fmt_duration(extract(epoch from now() - cur.since)) || ' ago)'
                 else '' end;

    if cur.source = 'mains' and not cur.is_on then
      msg := '⚡ Power cut at ' || at || late || '.';
    elsif cur.source = 'mains' then
      select * into today from powerlog.daily_summary('mains');
      msg := '✅ Power back at ' || at || late || ' after '
             || powerlog.fmt_duration(extract(epoch from cur.since - prev.since)) || '.'
             || E'\nToday: ' || today.count || case when today.count = 1 then ' cut, ' else ' cuts, ' end
             || powerlog.fmt_duration(today.minutes * 60) || ' without grid.';
    elsif cur.is_on then
      msg := '🛢️ Generator started at ' || at || late || '.';
    else
      msg := '🛢️ Generator stopped at ' || at || late || ' after '
             || powerlog.fmt_duration(extract(epoch from cur.since - prev.since)) || '.';
    end if;

    perform powerlog.send_telegram(msg);
    update powerlog.notify_state
       set is_on = cur.is_on, since = cur.since, updated_at = now()
     where source = cur.source;
  end loop;
  return null;
end
$$;

drop trigger if exists notify_changes on powerlog.events;
create trigger notify_changes
  after insert on powerlog.events
  for each statement
  execute function powerlog.notify_changes();

revoke all on function powerlog.send_telegram(text) from public, anon, authenticated, ha_reader;
revoke all on function powerlog.notify_changes() from public, anon, authenticated, ha_reader;
