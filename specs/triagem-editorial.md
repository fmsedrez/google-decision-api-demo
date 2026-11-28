# PRD: Triagem Editorial

- **Status:** Proposto (Aguardando Revisão)
- **Referência no Workshop:** Tarefa 1 (Gate 1 em `workshop.sh`)
- **Componentes Afetados:** Cloud Run (`function/`), Dataform/BigQuery (`definitions/`), Documentação (`CHANGELOG.md`)

---

## 1. Visão Geral

A feature **Triagem Editorial** expande o pipeline de avaliação de notícias da BBC News com a **Gemini Decisions API (`gemini-decision-1`)** para incorporar análise de risco factual e roteamento inteligente multi-critério. Em vez de decidir apenas entre publicação automática e revisão humana com base na confiança da categoria, o serviço passa a avaliar 4 dimensões simultâneas em um único *forward pass* e direcionar cada matéria para 4 filas editoriais especializadas, propagando esse novo contrato até as *assertions* e *marts* analíticos no BigQuery/Dataform.

---

## 2. Problema e Contexto Atual

Atualmente, a função HTTP no Cloud Run (`function/main.py`) envia 3 perguntas simultâneas à Gemini Decisions API (`category_pred`, `is_market_moving` e `editorial_urgency`) e define a fila `route` de forma binária (`auto_publish` vs. `human_review`) verificando exclusivamente se `category_confidence >= 0.75`.

Essa abordagem apresenta duas limitações operacionais para uma redação em escala:

1. **Ausência de filtro de risco factual:** Artigos com alta confiança temática (`category_confidence >= 0.75`), mas contendo alegações factuais sensíveis, estatísticas/valores financeiros específicos ou acusações legais, podem ser enviados diretamente para `auto_publish` sem passar por checagem de fatos.
2. **Falta de priorização para plantão/mercado:** Notícias urgentes ou com alto potencial de impacto financeiro (`is_market_moving` / `editorial_urgency`) não contam com uma fila dedicada (`breaking_desk`) separada do fluxo rotineiro de autopublicação.

---

## 3. Objetivos e Critérios de Sucesso

- **O1:** Avaliar a probabilidade de necessidade de checagem de fatos (`requires_fact_check`) no mesmo *forward pass* da Gemini Decisions API, sem chamadas extras ao modelo.
- **O2:** Classificar deterministicamente cada artigo em uma das 4 filas editoriais (`human_review`, `fact_check_queue`, `breaking_desk`, `auto_publish`) seguindo regras explícitas de precedência.
- **O3:** Atualizar contratos de qualidade (`assertions`) e visões analíticas (`marts`) no Dataform para expor métricas agregadas e uma fila priorizada de checagem de fatos no BigQuery.
- **O4:** Manter 100% de aprovação na suíte de testes unitários e validação de segurança (`./scripts/verify_security.sh`) e na validação fim a fim (`./workshop.sh validate`).

---

## 4. Escopo

### Dentro do Escopo (In-Scope)
- Adição da pergunta `requires_fact_check` (`type: "noul"`) em `DECISION_QUESTIONS` (`function/main.py`).
- Extração de `requires_fact_check_prob` em `evaluate_row` e inclusão no fallback `_error_reply` (`function/main.py`).
- Nova lógica de precedência de 4 rotas no cálculo de `route` (`function/main.py`).
- Atualização dos mocks e testes unitários cobrindo as 4 rotas e o fallback de erro (`function/tests/test_main.py`).
- Atualização das assertions da tabela de staging `definitions/staging/bbc_news_decisions_50.sqlx`.
- Adição da métrica `avg_fact_check_prob` em `definitions/marts/eval_routing_summary.sqlx`.
- Criação da nova view `definitions/marts/fact_check_priority_queue.sqlx`.
- Registro das alterações em `CHANGELOG.md` (`## [Unreleased]`).

### Fora do Escopo (Out-of-Scope)
- Medição de latência por chamada (`latency_ms`), matriz de confusão e CLI de relatório executivo (cobertos no PRD **Telemetria e Relatório**).
- Mudanças em provisionamento de IAM, Secret Manager ou configuração de rede do Cloud Run.

---

## 5. Requisitos Funcionais

### RF-01 — Pergunta de Risco Factual na Decisions API (`function/main.py`)
Adicionar a chave `"requires_fact_check"` ao dicionário `DECISION_QUESTIONS`:
- `"type"`: `"noul"`
- `"instructions"`: Instrução avaliando se o artigo contém alegações factuais sensíveis, estatísticas/valores financeiros específicos ou acusações legais que exijam checagem de fatos antes da publicação.
- `"criteria"`: Objeto contendo obrigatoriamente `"true_description"` e `"false_description"`.

### RF-02 — Extração e Fallback de `requires_fact_check_prob` (`function/main.py`)
- Em `evaluate_row`, ler `answers["requires_fact_check"].noul` e retornar `"requires_fact_check_prob"` arredondado com `round(float(...), 6)`.
- Em `_error_reply`, incluir `"requires_fact_check_prob": None` mantendo `"route": "human_review"`.

### RF-03 — Regras e Precedência de Roteamento (`function/main.py`)
Evoluir o cálculo de `"route"` aplicando estritamente a seguinte ordem de avaliação:

| Ordem | Condição | Rota (`route`) |
| :---: | :--- | :--- |
| **1** | `category_confidence < CONFIDENCE_THRESHOLD` (`0.75`) | `"human_review"` |
| **2** | `requires_fact_check_prob >= 0.70` | `"fact_check_queue"` |
| **3** | `editorial_urgency_score >= 2.5` **OU** `is_market_moving_prob >= 0.80` | `"breaking_desk"` |
| **4** | Caso contrário (demais artigos) | `"auto_publish"` |

### RF-04 — Testes Unitários (`function/tests/test_main.py`)
- Atualizar os mocks da Decisions API para incluir `requires_fact_check`.
- Adicionar testes unitários validando explicitamente cada uma das 4 rotas (incluindo desempate de precedência, como baixa confiança sobrepondo alto risco factual, e risco factual sobrepondo urgência/mercado) e o payload de `_error_reply`.

### RF-05 — Contratos e Marts Analíticos no Dataform (`definitions/`)
1. **`definitions/staging/bbc_news_decisions_50.sqlx`:**
   - Atualizar `assertions.rowConditions` para aceitar as 4 rotas válidas:
     ```sql
     JSON_VALUE(decision, '$.route') IN ('auto_publish', 'breaking_desk', 'fact_check_queue', 'human_review')
     ```
2. **`definitions/marts/eval_routing_summary.sqlx`:**
   - Extrair `SAFE.FLOAT64(decision.requires_fact_check_prob)` e expor a coluna agregada `avg_fact_check_prob` (média arredondada por `route`).
3. **`definitions/marts/fact_check_priority_queue.sqlx` (novo arquivo):**
   - Configurar como `type: "view"`, `name: "fact_check_priority_queue"`.
   - Ler de `${ref("bbc_news_decisions_50")}`.
   - Expor as colunas: `title`, `actual_category`, `category_pred`, `requires_fact_check_prob`, `editorial_urgency_score` e `route`.
   - Ordenar por `requires_fact_check_prob DESC`.

### RF-06 — Convenções de Changelog (`CHANGELOG.md`)
- Documentar as adições e alterações na seção `## [Unreleased]` do `CHANGELOG.md` seguindo o padrão *Keep a Changelog* definido em `AGENTS.md`.

---

## 6. Contrato de Dados (JSON da Remote Function)

### Resposta de Sucesso (`evaluate_row`)
```json
{
  "category_pred": "business",
  "category_confidence": 0.912345,
  "is_market_moving_prob": 0.845,
  "editorial_urgency_score": 2.6,
  "requires_fact_check_prob": 0.7421,
  "route": "fact_check_queue"
}
```

### Resposta de Fallback em Caso de Erro (`_error_reply`)
```json
{
  "category_pred": null,
  "category_confidence": null,
  "is_market_moving_prob": null,
  "editorial_urgency_score": null,
  "requires_fact_check_prob": null,
  "route": "human_review",
  "error": "Both title and body are empty."
}
```

---

## 7. Requisitos Não-Funcionais e de Segurança

- **Single Forward Pass:** As 4 perguntas devem ser enviadas juntas na mesma chamada `client.decisions.create(...)` para não multiplicar latência nem custo por artigo.
- **Isolamento de Falhas em Lote:** Falhas individuais por linha devem continuar retornando `_error_reply` sem abortar o lote HTTP enviado pelo BigQuery.
- **Segurança e Higienização:** Manter intactos os filtros de redação de segredos (`redact_secrets`), limites de tamanho de requisição/lote e ausência de endpoints `.run.app` concretos nos arquivos `.sqlx`.

---

## 8. Critérios de Aceite

- [ ] `DECISION_QUESTIONS["requires_fact_check"]` configurado com `type == "noul"` e `criteria` contendo `true_description` e `false_description`.
- [ ] `evaluate_row` retorna `requires_fact_check_prob` numérico e aplica a precedência exata `human_review` -> `fact_check_queue` -> `breaking_desk` -> `auto_publish`.
- [ ] `_error_reply` contém `"requires_fact_check_prob": None`.
- [ ] `definitions/staging/bbc_news_decisions_50.sqlx`, `definitions/marts/eval_routing_summary.sqlx` e `definitions/marts/fact_check_priority_queue.sqlx` criados/atualizados sem erros de compilação no Dataform.
- [ ] `CHANGELOG.md` atualizado em `## [Unreleased]`.
- [ ] `./scripts/verify_security.sh` executa sem falhas (testes unitários, `shellcheck`, scan de segredos e integridade de lockfile).
- [ ] Após deploy (`./workshop.sh deploy -q`), `./workshop.sh validate` aprova todos os 6 checks do Gate 1 no ambiente GCP.
