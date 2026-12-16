-- Votação dos pratos do Natal. Tudo isolado com prefixo natal_; não toca nas tabelas do app GTD.
create table public.natal_config (
  id int primary key default 1 check (id = 1),
  pin_hash text not null,
  status text not null default 'fechada' check (status in ('fechada','aberta','resultado')),
  falhas int not null default 0,
  bloqueado_ate timestamptz,
  versao bigint not null default 1
);

create table public.natal_pratos (
  id uuid primary key default gen_random_uuid(),
  categoria text not null check (categoria in ('salgado','doce')),
  nome text not null check (char_length(nome) between 1 and 80),
  autor text not null check (char_length(autor) between 1 and 60),
  foto text check (foto is null or char_length(foto) < 700000),
  foto_autor text check (foto_autor is null or char_length(foto_autor) < 200000),
  criado_em timestamptz not null default now()
);

create table public.natal_convidados (
  id uuid primary key default gen_random_uuid(),
  nome text not null check (char_length(nome) between 1 and 60),
  chave text not null unique,
  criado_em timestamptz not null default now()
);

create table public.natal_votos (
  id bigint generated always as identity primary key,
  prato_id uuid not null references public.natal_pratos(id) on delete cascade,
  convidado_id uuid not null references public.natal_convidados(id) on delete cascade,
  categoria text not null check (categoria in ('salgado','doce')),
  dispositivo text not null check (char_length(dispositivo) between 16 and 80),
  criado_em timestamptz not null default now(),
  unique (dispositivo, categoria),
  unique (convidado_id, categoria)
);

alter table public.natal_config enable row level security;
alter table public.natal_pratos enable row level security;
alter table public.natal_votos enable row level security;
alter table public.natal_convidados enable row level security;
revoke all on public.natal_config, public.natal_pratos, public.natal_votos, public.natal_convidados from anon, authenticated;

-- PIN inicial é trocado logo depois pelo valor real
insert into public.natal_config (pin_hash) values (extensions.crypt('trocar', extensions.gen_salt('bf')));

create or replace function public.natal_chave(p text) returns text
language sql immutable set search_path = '' as $$
  select regexp_replace(lower(trim(translate(p,
    'ÁÀÂÃÄáàâãäÉÈÊËéèêëÍÌÎÏíìîïÓÒÔÕÖóòôõöÚÙÛÜúùûüÇçÑñ',
    'AAAAAaaaaaEEEEeeeeIIIIiiiiOOOOOoooooUUUUuuuuCcNn'))), '\s+', ' ', 'g')
$$;

-- Confere o PIN, com trava de 10 min após 8 erros seguidos
create or replace function public.natal_pin_ok(p_pin text) returns boolean
language plpgsql security definer set search_path = '' as $$
declare c public.natal_config;
begin
  select * into c from public.natal_config where id = 1 for update;
  if c.bloqueado_ate is not null and c.bloqueado_ate > now() then
    return null;
  end if;
  if c.pin_hash = extensions.crypt(coalesce(p_pin,''), c.pin_hash) then
    update public.natal_config set falhas = 0, bloqueado_ate = null where id = 1;
    return true;
  end if;
  update public.natal_config
     set bloqueado_ate = case when c.falhas + 1 >= 8 then now() + interval '10 minutes' else null end,
         falhas = case when c.falhas + 1 >= 8 then 0 else c.falhas + 1 end
   where id = 1;
  return false;
end $$;

-- Público: estado leve para saber se algo mudou
create or replace function public.natal_versao() returns json
language sql stable security definer set search_path = '' as $$
  select json_build_object('status', status, 'versao', versao) from public.natal_config where id = 1
$$;

-- Público: pratos com fotos; resultado só quando ela revelar
create or replace function public.natal_estado() returns json
language sql stable security definer set search_path = '' as $$
  select json_build_object(
    'status', c.status,
    'versao', c.versao,
    'pratos', coalesce((select json_agg(json_build_object(
        'id', p.id, 'categoria', p.categoria, 'nome', p.nome, 'autor', p.autor,
        'foto', p.foto, 'foto_autor', p.foto_autor,
        'votos', case when c.status = 'resultado' then (select count(*) from public.natal_votos v where v.prato_id = p.id) end
      ) order by p.criado_em) from public.natal_pratos p), '[]'::json),
    'convidados', coalesce((select json_agg(json_build_object(
        'id', g.id, 'nome', g.nome,
        'votou', coalesce((select json_agg(v.categoria) from public.natal_votos v where v.convidado_id = g.id), '[]'::json)
      ) order by g.nome) from public.natal_convidados g), '[]'::json)
  ) from public.natal_config c where c.id = 1
$$;

-- Público: votos deste celular
create or replace function public.natal_meus_votos(p_dispositivo text) returns json
language sql stable security definer set search_path = '' as $$
  select coalesce(json_object_agg(categoria, prato_id), '{}'::json)
  from public.natal_votos where dispositivo = p_dispositivo
$$;

-- Público: votar (um voto por categoria por convidado e por celular; o convidado fica preso ao primeiro celular)
create or replace function public.natal_votar(p_dispositivo text, p_convidado uuid, p_prato uuid) returns json
language plpgsql security definer set search_path = '' as $$
declare c public.natal_config; v_cat text;
begin
  select * into c from public.natal_config where id = 1;
  if c.status <> 'aberta' then return json_build_object('ok', false, 'motivo', 'fechada'); end if;
  if char_length(coalesce(p_dispositivo,'')) not between 16 and 80 then return json_build_object('ok', false, 'motivo', 'invalido'); end if;
  if not exists (select 1 from public.natal_convidados where id = p_convidado) then return json_build_object('ok', false, 'motivo', 'convidado'); end if;
  select categoria into v_cat from public.natal_pratos where id = p_prato;
  if v_cat is null then return json_build_object('ok', false, 'motivo', 'prato'); end if;
  if exists (select 1 from public.natal_votos where convidado_id = p_convidado and dispositivo <> p_dispositivo) then
    return json_build_object('ok', false, 'motivo', 'outro_celular', 'categoria', v_cat);
  end if;
  if exists (select 1 from public.natal_votos where convidado_id = p_convidado and categoria = v_cat) then
    return json_build_object('ok', false, 'motivo', 'ja_votou_nome', 'categoria', v_cat);
  end if;
  if exists (select 1 from public.natal_votos where dispositivo = p_dispositivo and categoria = v_cat) then
    return json_build_object('ok', false, 'motivo', 'ja_votou_celular', 'categoria', v_cat);
  end if;
  insert into public.natal_votos (prato_id, convidado_id, categoria, dispositivo) values (p_prato, p_convidado, v_cat, p_dispositivo);
  return json_build_object('ok', true, 'categoria', v_cat);
exception when unique_violation then
  return json_build_object('ok', false, 'motivo', 'ja_votou_celular', 'categoria', v_cat);
end $$;

-- Admin: toda função confere o PIN e devolve json (sem exceção, para a trava de tentativas valer)
create or replace function public.natal_admin_entrar(p_pin text) returns json
language plpgsql security definer set search_path = '' as $$
declare ok boolean := public.natal_pin_ok(p_pin);
begin
  return json_build_object('ok', coalesce(ok,false), 'motivo', case when ok is null then 'bloqueado' when not ok then 'pin' end);
end $$;

create or replace function public.natal_admin_salvar_prato(p_pin text, p_id uuid, p_categoria text, p_nome text, p_autor text, p_foto text, p_foto_autor text)
returns json language plpgsql security definer set search_path = '' as $$
declare ok boolean := public.natal_pin_ok(p_pin); v_id uuid;
begin
  if ok is not true then return json_build_object('ok', false, 'motivo', case when ok is null then 'bloqueado' else 'pin' end); end if;
  if p_id is null then
    insert into public.natal_pratos (categoria, nome, autor, foto, foto_autor)
    values (p_categoria, trim(p_nome), trim(p_autor), p_foto, p_foto_autor) returning id into v_id;
  else
    update public.natal_pratos set categoria = p_categoria, nome = trim(p_nome), autor = trim(p_autor),
      foto = coalesce(p_foto, foto), foto_autor = coalesce(p_foto_autor, foto_autor)
    where id = p_id returning id into v_id;
    -- se mudou de categoria, os votos antigos nesse prato deixam de valer
    delete from public.natal_votos where prato_id = p_id and categoria <> p_categoria;
  end if;
  update public.natal_config set versao = versao + 1 where id = 1;
  return json_build_object('ok', true, 'id', v_id);
end $$;

create or replace function public.natal_admin_apagar_prato(p_pin text, p_id uuid) returns json
language plpgsql security definer set search_path = '' as $$
declare ok boolean := public.natal_pin_ok(p_pin);
begin
  if ok is not true then return json_build_object('ok', false, 'motivo', case when ok is null then 'bloqueado' else 'pin' end); end if;
  delete from public.natal_pratos where id = p_id;
  update public.natal_config set versao = versao + 1 where id = 1;
  return json_build_object('ok', true);
end $$;

create or replace function public.natal_admin_status(p_pin text, p_status text) returns json
language plpgsql security definer set search_path = '' as $$
declare ok boolean := public.natal_pin_ok(p_pin);
begin
  if ok is not true then return json_build_object('ok', false, 'motivo', case when ok is null then 'bloqueado' else 'pin' end); end if;
  if p_status not in ('fechada','aberta','resultado') then return json_build_object('ok', false, 'motivo', 'status'); end if;
  update public.natal_config set status = p_status, versao = versao + 1 where id = 1;
  return json_build_object('ok', true);
end $$;

create or replace function public.natal_admin_resultados(p_pin text) returns json
language plpgsql security definer set search_path = '' as $$
declare ok boolean := public.natal_pin_ok(p_pin);
begin
  if ok is not true then return json_build_object('ok', false, 'motivo', case when ok is null then 'bloqueado' else 'pin' end); end if;
  return json_build_object('ok', true,
    'contagem', coalesce((select json_object_agg(p.id, (select count(*) from public.natal_votos v where v.prato_id = p.id)) from public.natal_pratos p), '{}'::json),
    'eleitores', coalesce((select json_agg(json_build_object('id', g.id, 'nome', g.nome, 'categoria', v.categoria) order by v.criado_em) from public.natal_votos v join public.natal_convidados g on g.id = v.convidado_id), '[]'::json));
end $$;

create or replace function public.natal_admin_zerar_votos(p_pin text) returns json
language plpgsql security definer set search_path = '' as $$
declare ok boolean := public.natal_pin_ok(p_pin);
begin
  if ok is not true then return json_build_object('ok', false, 'motivo', case when ok is null then 'bloqueado' else 'pin' end); end if;
  delete from public.natal_votos where true;
  update public.natal_config set versao = versao + 1 where id = 1;
  return json_build_object('ok', true);
end $$;

create or replace function public.natal_admin_trocar_pin(p_pin text, p_novo text) returns json
language plpgsql security definer set search_path = '' as $$
declare ok boolean := public.natal_pin_ok(p_pin);
begin
  if ok is not true then return json_build_object('ok', false, 'motivo', case when ok is null then 'bloqueado' else 'pin' end); end if;
  if char_length(coalesce(p_novo,'')) < 4 then return json_build_object('ok', false, 'motivo', 'curto'); end if;
  update public.natal_config set pin_hash = extensions.crypt(p_novo, extensions.gen_salt('bf')) where id = 1;
  return json_build_object('ok', true);
end $$;

create or replace function public.natal_admin_add_convidados(p_pin text, p_nomes text[]) returns json
language plpgsql security definer set search_path = '' as $$
declare ok boolean := public.natal_pin_ok(p_pin); n text; v_add int := 0;
begin
  if ok is not true then return json_build_object('ok', false, 'motivo', case when ok is null then 'bloqueado' else 'pin' end); end if;
  foreach n in array coalesce(p_nomes, '{}') loop
    n := regexp_replace(trim(n), '\s+', ' ', 'g');
    if char_length(n) between 1 and 60 then
      insert into public.natal_convidados (nome, chave) values (n, public.natal_chave(n)) on conflict (chave) do nothing;
      if found then v_add := v_add + 1; end if;
    end if;
  end loop;
  update public.natal_config set versao = versao + 1 where id = 1;
  return json_build_object('ok', true, 'adicionados', v_add);
end $$;

create or replace function public.natal_admin_apagar_convidado(p_pin text, p_id uuid) returns json
language plpgsql security definer set search_path = '' as $$
declare ok boolean := public.natal_pin_ok(p_pin);
begin
  if ok is not true then return json_build_object('ok', false, 'motivo', case when ok is null then 'bloqueado' else 'pin' end); end if;
  delete from public.natal_convidados where id = p_id;
  update public.natal_config set versao = versao + 1 where id = 1;
  return json_build_object('ok', true);
end $$;

-- Apaga os votos de uma pessoa (ex.: alguém votou no nome errado), para ela votar de novo
create or replace function public.natal_admin_liberar_convidado(p_pin text, p_id uuid) returns json
language plpgsql security definer set search_path = '' as $$
declare ok boolean := public.natal_pin_ok(p_pin);
begin
  if ok is not true then return json_build_object('ok', false, 'motivo', case when ok is null then 'bloqueado' else 'pin' end); end if;
  delete from public.natal_votos where convidado_id = p_id;
  update public.natal_config set versao = versao + 1 where id = 1;
  return json_build_object('ok', true);
end $$;

-- Funções internas não ficam expostas na API
revoke execute on function public.natal_pin_ok(text), public.natal_chave(text) from public, anon, authenticated;
