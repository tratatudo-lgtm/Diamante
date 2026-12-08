\set ON_ERROR_STOP on
-- Isolated PostgreSQL regression test for purchase idempotency replay.
CREATE EXTENSION IF NOT EXISTS pgcrypto;
DO $$ BEGIN
 IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='anon') THEN CREATE ROLE anon NOLOGIN; END IF;
 IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
 IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='service_role') THEN CREATE ROLE service_role NOLOGIN BYPASSRLS; END IF;
END $$;

CREATE TABLE public.lojas (
 id uuid PRIMARY KEY, nome text NOT NULL, ativo boolean NOT NULL DEFAULT true
);
CREATE TABLE public.funcionarios (
 id uuid PRIMARY KEY, nome_completo text NOT NULL, role text NOT NULL,
 ativo boolean NOT NULL DEFAULT true, loja_id uuid REFERENCES public.lojas(id)
);
CREATE TABLE public.transacoes (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 idempotency_key uuid, loja_id uuid NOT NULL REFERENCES public.lojas(id),
 funcionario_id uuid NOT NULL REFERENCES public.funcionarios(id),
 cliente_nome text NOT NULL, cliente_cc text NOT NULL, cliente_contacto text,
 tipo_peca text NOT NULL, metal text NOT NULL, peso_gramas numeric NOT NULL,
 valor_final numeric NOT NULL, valor_sugerido numeric NOT NULL,
 cotacao_spot_dia numeric NOT NULL, cotacao_dia numeric NOT NULL,
 margem_aplicada numeric NOT NULL, descricao text, estado text NOT NULL,
 cotacao_origem text, cotacao_moeda text, cotacao_unidade text,
 cotacao_observada_em timestamptz,
 declaracao_assinada_id uuid
);
CREATE UNIQUE INDEX transacoes_idempotency_key_uidx
 ON public.transacoes(idempotency_key)
 WHERE idempotency_key IS NOT NULL;

CREATE TABLE public.inventario_fisico (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 loja_atual_id uuid NOT NULL REFERENCES public.lojas(id),
 transacao_origem_id uuid REFERENCES public.transacoes(id),
 codigo_unico text NOT NULL, tipo_peca text NOT NULL, metal text NOT NULL,
 peso_gramas numeric NOT NULL, estado text NOT NULL
);
INSERT INTO public.lojas(id,nome) VALUES
 ('11111111-1111-4111-8111-111111111111','Loja teste');
INSERT INTO public.funcionarios(id,nome_completo,role,loja_id) VALUES
 ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','Funcionário teste','funcionario','11111111-1111-4111-8111-111111111111');

CREATE TABLE public.store_purchase_consent_evidence (
 id uuid PRIMARY KEY, idempotency_key uuid NOT NULL UNIQUE,
 funcionario_id uuid NOT NULL REFERENCES public.funcionarios(id),
 loja_id uuid NOT NULL REFERENCES public.lojas(id),
 cliente_nome text NOT NULL, cliente_documento text NOT NULL,
 storage_path text NOT NULL UNIQUE, mime_type text NOT NULL,
 tamanho_bytes bigint NOT NULL, sha256 text NOT NULL,
 versao_declaracao text NOT NULL DEFAULT 'declaracao-compra-v1',
 uploaded_at timestamptz NOT NULL DEFAULT now()
);

\ir ../../supabase/migrations/20261116140000_snapshot_daily_gold_quote_on_purchase.sql
\ir ../../supabase/migrations/20261117170000_allow_admin_store_operations.sql
\ir ../../supabase/migrations/20261119100000_reject_divergent_purchase_replays.sql
\ir ../../supabase/migrations/20261119110000_remove_unbound_purchase_rpc_and_store_actor_role.sql
\ir ../../supabase/migrations/20261208095014_restore_admin_store_purchase_scope.sql
INSERT INTO public.store_purchase_consent_evidence (id,idempotency_key,funcionario_id,loja_id,cliente_nome,cliente_documento,storage_path,mime_type,tamanho_bytes,sha256,actor_role) VALUES ('33333333-3333-4333-8333-333333333333','22222222-2222-4222-8222-222222222222','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','11111111-1111-4111-8111-111111111111','Cliente teste','CC123','test/key/doc.pdf','application/pdf',100,repeat('a',64),'funcionario');

DO $test$
DECLARE
 v_key uuid := '22222222-2222-4222-8222-222222222222';
 v_result jsonb; v_count integer; v_failed boolean;
 v_func uuid := 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
 v_store uuid := '11111111-1111-4111-8111-111111111111';
 v_stamp timestamptz := '2026-11-19T10:00:00Z';
 v_base jsonb := jsonb_build_object(
  'cliente_nome','Cliente teste','cliente_cc','CC123','cliente_contacto','912345678',
  'tipo_peca','Anel','metal','Ouro','peso_gramas',10,
  'valor_final',500,'valor_sugerido',600,'cotacao_spot',75,'margem',16.67,
  'descricao','Compra teste','cotacao_origem','fonte_teste','cotacao_moeda','EUR',
  'cotacao_unidade','EUR/g_ouro_fino','cotacao_observada_em','2026-11-19T10:00:00Z'
 );
 v_payload jsonb;
BEGIN
 v_payload:=v_base;
 v_result:=public.create_store_purchase(v_key,v_func,v_store,
  v_payload->>'cliente_nome',v_payload->>'cliente_cc',v_payload->>'cliente_contacto',
  v_payload->>'tipo_peca',v_payload->>'metal',(v_payload->>'peso_gramas')::numeric,
  (v_payload->>'valor_final')::numeric,(v_payload->>'valor_sugerido')::numeric,
  (v_payload->>'cotacao_spot')::numeric,(v_payload->>'margem')::numeric,
  v_payload->>'descricao',v_payload->>'cotacao_origem',v_payload->>'cotacao_moeda',
  v_payload->>'cotacao_unidade',(v_payload->>'cotacao_observada_em')::timestamptz,'33333333-3333-4333-8333-333333333333');
 IF coalesce((v_result->>'_idempotent_replay')::boolean,true) THEN
  RAISE EXCEPTION 'A primeira compra não foi marcada como criação original';
 END IF;

 -- An identical retry must return the original transaction and create no second item.
 v_result:=public.create_store_purchase(v_key,v_func,v_store,
  v_payload->>'cliente_nome',v_payload->>'cliente_cc',v_payload->>'cliente_contacto',
  v_payload->>'tipo_peca',v_payload->>'metal',(v_payload->>'peso_gramas')::numeric,
  (v_payload->>'valor_final')::numeric,(v_payload->>'valor_sugerido')::numeric,
  (v_payload->>'cotacao_spot')::numeric,(v_payload->>'margem')::numeric,
  v_payload->>'descricao',v_payload->>'cotacao_origem',v_payload->>'cotacao_moeda',
  v_payload->>'cotacao_unidade',(v_payload->>'cotacao_observada_em')::timestamptz,'33333333-3333-4333-8333-333333333333');
 IF NOT coalesce((v_result->>'_idempotent_replay')::boolean,false) THEN
  RAISE EXCEPTION 'Replay idêntico não foi reconhecido';
 END IF;

 -- Change each quote-related field independently; every replay must be rejected.
 FOR v_payload IN
  SELECT v_base || jsonb_build_object(k,val)
  FROM (VALUES
   ('valor_sugerido','601'),('cotacao_spot','76'),('margem','17'),
   ('cotacao_origem','outra_fonte'),('cotacao_moeda','USD'),
   ('cotacao_unidade','USD/g'),('cotacao_observada_em','2026-11-19T10:01:00Z')
  ) AS changes(k,val)
 LOOP
  v_failed:=false;
  BEGIN
   PERFORM public.create_store_purchase(v_key,v_func,v_store,
    v_payload->>'cliente_nome',v_payload->>'cliente_cc',v_payload->>'cliente_contacto',
    v_payload->>'tipo_peca',v_payload->>'metal',(v_payload->>'peso_gramas')::numeric,
    (v_payload->>'valor_final')::numeric,(v_payload->>'valor_sugerido')::numeric,
    (v_payload->>'cotacao_spot')::numeric,(v_payload->>'margem')::numeric,
    v_payload->>'descricao',v_payload->>'cotacao_origem',v_payload->>'cotacao_moeda',
    v_payload->>'cotacao_unidade',(v_payload->>'cotacao_observada_em')::timestamptz,'33333333-3333-4333-8333-333333333333');
  EXCEPTION WHEN SQLSTATE '42501' OR SQLSTATE '22023' THEN v_failed:=true;
  END;
  IF NOT v_failed THEN
   RAISE EXCEPTION 'Replay divergente não foi rejeitado: %',v_payload;
  END IF;
 END LOOP;

 SELECT count(*) INTO v_count FROM public.transacoes WHERE idempotency_key=v_key;
 IF v_count<>1 THEN RAISE EXCEPTION 'Número de transacções inesperado: %',v_count; END IF;
 SELECT count(*) INTO v_count FROM public.inventario_fisico
 WHERE transacao_origem_id=(v_result->>'id')::uuid;
 IF v_count<>1 THEN RAISE EXCEPTION 'Número de itens de inventário inesperado: %',v_count; END IF;
END $test$;
SELECT 'POSTGRES_STORE_PURCHASE_IDEMPOTENCY_OK' AS result;

-- Exercise the final function, not an earlier version of the admin migration.
INSERT INTO public.lojas(id,nome,ativo) VALUES
 ('11111111-1111-4111-8111-111111111112','Loja B',true),
 ('11111111-1111-4111-8111-111111111113','Loja inativa',false);
INSERT INTO public.funcionarios(id,nome_completo,role,loja_id,ativo) VALUES
 ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaab','Admin teste','admin',NULL,true),
 ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaac','Admin inativo','admin',NULL,false),
 ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaad','Operador inativo','funcionario','11111111-1111-4111-8111-111111111111',false),
 ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaae','Outro perfil','viewer',NULL,true);

CREATE FUNCTION pg_temp.try_purchase(k uuid, actor uuid, store_id uuid, evidence uuid, quote numeric DEFAULT 75)
RETURNS jsonb LANGUAGE sql AS $$
 SELECT public.create_store_purchase(k,actor,store_id,'Cliente teste','CC123','912345678',
 'Anel','Ouro',10,500,600,quote,16.67,'Compra teste','fonte_teste','EUR','EUR/g_ouro_fino',
 '2026-11-19T10:00:00Z'::timestamptz,evidence)
$$;

DO $test$
DECLARE
 v_admin uuid := 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaab';
 v_staff uuid := 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
 v_store_a uuid := '11111111-1111-4111-8111-111111111111';
 v_store_b uuid := '11111111-1111-4111-8111-111111111112';
 v_inactive_store uuid := '11111111-1111-4111-8111-111111111113';
 v_signature text := 'public.create_store_purchase(uuid,uuid,uuid,text,text,text,text,text,numeric,numeric,numeric,numeric,numeric,text,text,text,text,timestamptz,uuid)';
 v_key uuid; v_doc uuid; v_result jsonb; v_retry jsonb; v_case record;
 v_failed boolean;
BEGIN
 IF has_function_privilege('anon',v_signature,'EXECUTE')
    OR has_function_privilege('authenticated',v_signature,'EXECUTE')
    OR NOT has_function_privilege('service_role',v_signature,'EXECUTE') THEN
   RAISE EXCEPTION 'Permissões RPC incorretas';
 END IF;
 IF (SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
     WHERE n.nspname='public' AND p.proname='create_store_purchase') <> 1 THEN
   RAISE EXCEPTION 'Assinatura antiga ainda disponível';
 END IF;

 -- Admin without a home store can register purchases in both active stores.
 FOR v_case IN SELECT unnest(ARRAY[v_store_a,v_store_b]) AS store_id LOOP
   v_key := gen_random_uuid(); v_doc := gen_random_uuid();
   INSERT INTO public.store_purchase_consent_evidence
    (id,idempotency_key,funcionario_id,loja_id,cliente_nome,cliente_documento,storage_path,mime_type,tamanho_bytes,sha256,actor_role)
   VALUES (v_doc,v_key,v_admin,v_case.store_id,'Cliente teste','CC123',v_doc::text,'application/pdf',100,repeat('a',64),'admin');
   v_result := pg_temp.try_purchase(v_key,v_admin,v_case.store_id,v_doc);
   IF v_result->>'registado_por_role' IS DISTINCT FROM 'admin'
      OR v_result->>'funcionario_id' IS DISTINCT FROM v_admin::text
      OR v_result->>'loja_id' IS DISTINCT FROM v_case.store_id::text
      OR v_result->>'estado' IS DISTINCT FROM 'pendente_aprovacao'
      OR v_result->>'_idempotent_replay' IS DISTINCT FROM 'false' THEN
     RAISE EXCEPTION 'Compra administrativa inválida: %',v_result;
   END IF;
   v_retry := pg_temp.try_purchase(v_key,v_admin,v_case.store_id,v_doc);
   IF v_retry->>'id' IS DISTINCT FROM v_result->>'id'
      OR v_retry->>'_idempotent_replay' IS DISTINCT FROM 'true'
      OR (SELECT count(*) FROM public.transacoes WHERE idempotency_key=v_key) <> 1
      OR (SELECT count(*) FROM public.inventario_fisico WHERE transacao_origem_id=(v_result->>'id')::uuid AND estado='pendente_aprovacao') <> 1 THEN
      RAISE EXCEPTION 'Replay administrativo duplicado ou inventário inválido';
   END IF;
   v_failed := false;
   BEGIN
     PERFORM pg_temp.try_purchase(v_key,v_admin,v_case.store_id,v_doc,76);
   EXCEPTION WHEN SQLSTATE '42501' THEN v_failed := true;
   END;
   IF NOT v_failed THEN RAISE EXCEPTION 'Replay administrativo divergente aceite'; END IF;
 END LOOP;

 -- Each denial receives matching metadata except where the role itself is forged.
 FOR v_case IN SELECT * FROM (VALUES
   (v_staff,v_store_b,'funcionario','funcionário noutra loja'),
   (v_admin,v_inactive_store,'admin','loja inativa'),
   ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaac'::uuid,v_store_a,'admin','admin inativo'),
   ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaad'::uuid,v_store_a,'funcionario','funcionário inativo'),
   ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaae'::uuid,v_store_a,'admin','perfil não autorizado'),
   (v_admin,v_store_a,'funcionario','evidência com perfil falso'),
   (v_staff,v_store_a,'admin','evidência com perfil falso')
 ) AS cases(actor,store_id,evidence_role,description) LOOP
   v_key := gen_random_uuid(); v_doc := gen_random_uuid();
   INSERT INTO public.store_purchase_consent_evidence
    (id,idempotency_key,funcionario_id,loja_id,cliente_nome,cliente_documento,storage_path,mime_type,tamanho_bytes,sha256,actor_role)
   VALUES (v_doc,v_key,v_case.actor,v_case.store_id,'Cliente teste','CC123',v_doc::text,'application/pdf',100,repeat('a',64),v_case.evidence_role);
   v_failed := false;
   BEGIN
     PERFORM pg_temp.try_purchase(v_key,v_case.actor,v_case.store_id,v_doc);
   EXCEPTION WHEN SQLSTATE '42501' THEN v_failed := true;
   END;
   IF NOT v_failed OR EXISTS (SELECT 1 FROM public.transacoes WHERE idempotency_key=v_key) THEN
     RAISE EXCEPTION 'Operação indevida: %',v_case.description;
   END IF;
 END LOOP;
END $test$;
SELECT 'POSTGRES_STORE_ADMIN_SCOPE_OK' AS result;
