# PRD: Telemetria e Relatório

- **Status:** Proposto (Aguardando Revisão)
- **Referência no Workshop:** Tarefa 2 (Gate 2 em `workshop.sh`)
- **Pré-requisito:** Feature **Triagem Editorial** (`specs/triagem-editorial.md`) implementada
- **Componentes Afetados:** Cloud Run (`function/`), Dataform/BigQuery (`definitions/marts/`), Scripts CLI (`scripts/report.sh`), Documentação (`CHANGELOG.md`)

---

## 1. Visão Geral

A feature **Telemetria e Relatório** adiciona observabilidade de desempenho e diagnóstico de qualidade de classificação ao pipeline da **Gemini Decisions API (`gemini-decision-1`)**, além de entregar uma ferramenta executiva de linha de comando (`scripts/report.sh`). Com ela, a engenharia passa a medir a latência real por artigo (`latency_ms`), identificar confusões entre categorias editoriais no BigQuery/Dataform e consultar um relatório consolidado diretamente no terminal (em modo conectado ao BigQuery ou em modo demonstrativo `--offline`).

---

## 2. Problema e Contexto Atual

Com a triagem editorial operando em 4 filas, permanecem três lacunas para operação e avaliação contínua do benchmark:

1. **Falta de telemetria de latência por artigo:** A função Cloud Run não registra quanto tempo cada chamada à Gemini Decisions API leva, impossibilitando calcular médias, medianas (P50), caudas de latência (P95) e máximos por categoria no BigQuery.
2. **Diagnóstico limitado de erros entre classes:** O mart atual (`eval_accuracy_by_category`) mostra a taxa de acerto por categoria, mas não revela para *qual* categoria incorreta os artigos estão sendo desviados (ex.: `business` classificado como `politics`).
3. **Dependência do Console Web para inspeção:** Não há um utilitário CLI no repositório para visualizar rapidamente o panorama consolidado do benchmark (acurácia, filas, latência e matriz de confusão) direto no terminal ou em pipelines de CI.

---

## 3. Objetivos e Critérios de Sucesso

- **O1:** Instrumentar a duração exata da chamada à Gemini Decisions API em milissegundos (`latency_ms`) usando relógio monotônico, preservando 100% de compatibilidade com os campos da feature **Triagem Editorial**.
- **O2:** Disponibilizar no Dataform duas novas views analíticas: estatísticas de latência (`eval_latency_stats`) e matriz de confusão (`eval_confusion_matrix`).
- **O3:** Disponibilizar o script executável `scripts/report.sh` com suporte a `--help`, `--offline` e execução ao vivo via `bq query`, em total conformidade com os controles de segurança e `shellcheck`.
- **O4:** Aprovar integralmente `./scripts/verify_security.sh` e todos os 6 gates finais de `./workshop.sh validate`.

---

## 4. Escopo

### Dentro do Escopo (In-Scope)
- Medição de `latency_ms` com `time.perf_counter()` em `evaluate_row` e inclusão de `"latency_ms": None` em `_error_reply` (`function/main.py`).
- Atualização e adição de testes unitários para `latency_ms` (`function/tests/test_main.py`).
- Criação da view `definitions/marts/eval_latency_stats.sqlx`.
- Criação da view `definitions/marts/eval_confusion_matrix.sqlx`.
- Criação do CLI executável `scripts/report.sh` (`--help`, `--offline` e consulta ao BigQuery).
- Registro das entregas em `CHANGELOG.md` (`## [Unreleased]`).

### Fora do Escopo (Out-of-Scope)
- Integração com ferramentas externas de visualização (Looker Studio, Grafana) ou exportação de traces OpenTelemetry/Cloud Trace.
- Alteração nos limiares ou regras de precedência das 4 filas definidos em **Triagem Editorial**.

---

## 5. Requisitos Funcionais

### RF-01 — Telemetria de Latência no Cloud Run (`function/main.py`)
- Em `evaluate_row`, medir o tempo decorrido ao redor da chamada `client.decisions.create(...)` utilizando `time.perf_counter()`.
- Retornar no dicionário de resposta o campo `"latency_ms"` como número de ponto flutuante `>= 0` em milissegundos (ex.: `round((t_end - t_start) * 1000, 2)`).
- Manter todos os campos existentes, incluindo `"requires_fact_check_prob"` e `"route"`.
- Em `_error_reply`, adicionar a chave `"latency_ms": None`.

### RF-02 — Testes Unitários (`function/tests/test_main.py`)
- Validar que `evaluate_row` inclui `"latency_ms"` numérico (`int` ou `float`) com valor `>= 0`.
- Validar que `_error_reply` inclui `"latency_ms": None`.

### RF-03 — Mart de Estatísticas de Latência (`definitions/marts/eval_latency_stats.sqlx`)
- Criar definição Dataform configurada como `type: "view"`, `name: "eval_latency_stats"`.
- Ler de `${ref("bbc_news_decisions_50")}` extraindo `SAFE.FLOAT64(decision.latency_ms)`.
- Calcular as métricas de latência agrupadas por categoria (ou com `ROLLUP(actual_category)` seguindo o padrão de `eval_accuracy_by_category.sqlx`):
  - `avg_latency_ms` (média)
  - `p50_latency_ms` (percentil 50 / mediana)
  - `p95_latency_ms` (percentil 95)
  - `max_latency_ms` (máximo)

### RF-04 — Mart de Matriz de Confusão (`definitions/marts/eval_confusion_matrix.sqlx`)
- Criar definição Dataform configurada como `type: "view"`, `name: "eval_confusion_matrix"`.
- Ler de `${ref("bbc_news_decisions_50")}`.
- Agrupar por `actual_category` e `JSON_VALUE(decision, '$.category_pred') AS category_pred`.
- Expor pelo menos:
  - `actual_category`
  - `category_pred`
  - `article_count` (contagem de artigos no par real x previsto)
  - `share_pct` (participação percentual arredondada para evidenciar concentração de acertos e confusões entre classes).

### RF-05 — CLI de Relatório Executivo (`scripts/report.sh`)
Criar o script `scripts/report.sh` com permissão de execução (`chmod +x`):
- **Flags suportadas:**
  - `-h` / `--help`: Exibe instruções de uso, flags e variáveis de ambiente suportadas, encerrando com código `0`.
  - `--offline`: Imprime no terminal um relatório demonstrativo formatado sem realizar chamadas ao GCP/BigQuery (ideal para validação local rápida e CI), encerrando com código `0`.
  - **Modo padrão (sem `--offline`):** Consulta via `bq query --use_legacy_sql=false` os marts do dataset `${PROJECT_ID}.${BQ_DATASET}` (acurácia por categoria, resumo das filas de roteamento, estatísticas de latência e matriz de confusão) e imprime o painel consolidado no terminal.
- **Configuração por ambiente:** Respeitar `PROJECT_ID` (com fallback para `~/project_id.txt` ou `gcloud config get-value project`), `BQ_DATASET` (padrão: `bbc_news_eval`) e `BQ_LOCATION` (padrão: `US`).

### RF-06 — Convenções de Changelog (`CHANGELOG.md`)
- Atualizar a seção `## [Unreleased]` do `CHANGELOG.md` registrando a telemetria `latency_ms`, os novos marts e o `scripts/report.sh` conforme `AGENTS.md`.

---

## 6. Contrato de Dados e Interface CLI

### Resposta de Sucesso Atualizada (`evaluate_row`)
```json
{
  "category_pred": "tech",
  "category_confidence": 0.93,
  "is_market_moving_prob": 0.15,
  "editorial_urgency_score": 1.0,
  "requires_fact_check_prob": 0.1,
  "latency_ms": 142.35,
  "route": "auto_publish"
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
  "latency_ms": null,
  "route": "human_review",
  "error": "RuntimeError: GEMINI_API_KEY environment variable is not configured."
}
```

### Interface de Linha de Comando (`scripts/report.sh`)
```bash
./scripts/report.sh --help      # Instruções de uso (exit 0)
./scripts/report.sh --offline   # Relatório demonstrativo sem chamadas GCP (exit 0)
./scripts/report.sh             # Relatório executivo consultando BigQuery ao vivo
```

---

## 7. Requisitos Não-Funcionais e de Segurança

- **Hardening de Shell Script:** `scripts/report.sh` deve iniciar obrigatoriamente com `#!/usr/bin/env bash`, `set -euo pipefail` e `umask 077`, além de passar sem erros ou avisos em `bash -n` e `shellcheck` (verificados automaticamente por `./scripts/verify_security.sh`).
- **Relógio Monotônico:** O cálculo de `latency_ms` deve usar `time.perf_counter()` (e não `time.time()`), evitando valores negativos ou distorcidos por sincronização NTP.
- **Retrocompatibilidade:** Nenhuma chave ou regra introduzida na feature **Triagem Editorial** pode ser removida ou quebrada.

---

## 8. Critérios de Aceite

- [ ] `evaluate_row` retorna `latency_ms` numérico (`>= 0`) medido com `time.perf_counter()`, mantendo `requires_fact_check_prob` e as 4 rotas.
- [ ] `_error_reply` inclui `"latency_ms": None`.
- [ ] `definitions/marts/eval_latency_stats.sqlx` e `definitions/marts/eval_confusion_matrix.sqlx` criados e compilando sem erros no Dataform.
- [ ] `scripts/report.sh` possui permissão de execução (`+x`), passa em `bash -n` e `shellcheck`, e funciona com `--help`, `--offline` e contra o BigQuery ao vivo.
- [ ] `CHANGELOG.md` atualizado em `## [Unreleased]`.
- [ ] `./scripts/verify_security.sh` executa com 100% de aprovação.
- [ ] Após deploy (`./workshop.sh deploy -q`), `./workshop.sh validate` aprova todos os 6 checks do Gate 2 e emite o certificado de conclusão do workshop.
