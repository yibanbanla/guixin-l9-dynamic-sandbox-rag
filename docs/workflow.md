# 归心 L9 Agent 工作流与状态机

## 1. 目标链路

本链路把静态题库模式改造为可追溯的动态战役系统：

```mermaid
flowchart LR
    A["Resume + Selected Subskills"] --> B["Ingestion Agent"]
    B --> C["Candidate_DNA.json"]
    C --> D["Battlefield Agent"]
    D --> E["Question Instance + Ability Bindings"]
    E --> F["Sandbox / PRD Combat"]
    F --> G["X-RAG Agent"]
    G --> F
    F --> H["Battle Log"]
    H --> I["Oracle Judge Agent"]
    I --> J["Ability Ledger"]
    J --> K["Candidate Vectors 32/128/1024"]
    K --> L["B-side Hybrid Search"]
```

## 2. 战役生命周期 FSM

```mermaid
stateDiagram-v2
    [*] --> PROVISIONING
    PROVISIONING --> COMBAT_ACTIVE: blueprint_ready
    PROVISIONING --> FALLBACK_BLUEPRINT: llm_timeout_gt_15s or json_invalid
    FALLBACK_BLUEPRINT --> COMBAT_ACTIVE: fallback_loaded
    COMBAT_ACTIVE --> X_RAG_PENDING: checkpoint_triggered
    X_RAG_PENDING --> COMBAT_ACTIVE: followup_injected
    X_RAG_PENDING --> COMBAT_ACTIVE: noop
    COMBAT_ACTIVE --> EVALUATING: submitted or timebox_exceeded
    EVALUATING --> CERTIFIED: judge_passed and vector_published
    EVALUATING --> FAILED: judge_failed or evidence_invalid
    EVALUATING --> HUMAN_REVIEW: fraud_flag or schema_violation
    HUMAN_REVIEW --> CERTIFIED: reviewer_approved
    HUMAN_REVIEW --> FAILED: reviewer_rejected
```

## 3. Python 伪代码

```python
from enum import Enum
from pydantic import BaseModel, ValidationError


class CombatState(str, Enum):
    PROVISIONING = "PROVISIONING"
    FALLBACK_BLUEPRINT = "FALLBACK_BLUEPRINT"
    COMBAT_ACTIVE = "COMBAT_ACTIVE"
    X_RAG_PENDING = "X_RAG_PENDING"
    EVALUATING = "EVALUATING"
    HUMAN_REVIEW = "HUMAN_REVIEW"
    CERTIFIED = "CERTIFIED"
    FAILED = "FAILED"


class CircuitBreaker:
    def __init__(self, max_failures: int = 3):
        self.max_failures = max_failures
        self.failures = 0

    def record_success(self) -> None:
        self.failures = 0

    def record_failure(self) -> None:
        self.failures += 1

    @property
    def opened(self) -> bool:
        return self.failures >= self.max_failures


async def run_l9_combat(ctx):
    state = CombatState.PROVISIONING
    breaker = CircuitBreaker(max_failures=3)

    try:
        role_schema = await load_role_schema(ctx.role_code)
        candidate_dna = await call_agent_json(
            name="ingestion",
            prompt="prompts/ingestion_agent.md",
            payload={
                "candidate_id": ctx.candidate_id,
                "assessment_id": ctx.assessment_id,
                "resume_text": ctx.resume_text,
                "candidate_selected_subskills": ctx.selected_subskills,
                "job_description": ctx.job_description,
                "role_schema": role_schema,
            },
            timeout_seconds=12,
        )
        validate_allowed_atoms(candidate_dna, role_schema.allowed_atom_ids)

        try:
            battlefield = await call_agent_json(
                name="battlefield",
                prompt="prompts/battlefield_agent.md",
                payload={
                    "assessment_id": ctx.assessment_id,
                    "candidate_dna": candidate_dna,
                    "role_schema": role_schema,
                    "role_blueprint": await load_role_blueprint(ctx.role_code),
                    "timebox_minutes": ctx.timebox_minutes,
                },
                timeout_seconds=15,
            )
        except TimeoutError:
            state = CombatState.FALLBACK_BLUEPRINT
            battlefield = await load_fallback_blueprint(ctx.role_code)

        validate_weight_sum(battlefield["question_ability_bindings"])
        persist_question_instance(battlefield)
        state = CombatState.COMBAT_ACTIVE

        while not ctx.timebox_exceeded():
            event_window = await collect_event_window(ctx.assessment_id)
            if not checkpoint_reached(event_window):
                continue

            state = CombatState.X_RAG_PENDING
            xrag_event = await call_agent_json(
                name="xrag",
                prompt="prompts/xrag_agent.md",
                payload={
                    "assessment_id": ctx.assessment_id,
                    "battlefield_id": battlefield["battlefield_id"],
                    "allowed_atom_ids": role_schema.allowed_atom_ids,
                    "xr_trigger_plan": battlefield["xr_trigger_plan"],
                    "event_window": event_window,
                    "debounce_policy": {
                        "min_seconds_between_triggers": 60,
                        "max_triggers_per_assessment": 5,
                    },
                },
                timeout_seconds=8,
            )
            if xrag_event["action"] == "INJECT_FOLLOWUP":
                await inject_runtime_event(xrag_event["runtime_injection"])
                await push_followup_to_candidate(xrag_event["followup"])
            state = CombatState.COMBAT_ACTIVE

            if ctx.submitted:
                break

        state = CombatState.EVALUATING
        battle_log = await build_battle_log(ctx.assessment_id)
        judge_result = await call_agent_json(
            name="oracle_judge",
            prompt="prompts/oracle_judge_agent.md",
            payload={
                "assessment_id": ctx.assessment_id,
                "candidate_id": ctx.candidate_id,
                "role_schema": role_schema,
                "question_ability_bindings": battlefield["question_ability_bindings"],
                "battle_log": battle_log,
            },
            timeout_seconds=20,
        )

        validate_allowed_atoms(judge_result, role_schema.allowed_atom_ids)
        validate_evidence_refs(judge_result, battle_log)
        await write_ability_ledger(judge_result)
        await recompute_candidate_snapshots(ctx.candidate_id)
        await publish_candidate_vectors(ctx.candidate_id)
        state = CombatState.CERTIFIED
        breaker.record_success()
        return {"state": state, "result": judge_result}

    except ValidationError as exc:
        breaker.record_failure()
        await persist_failure(ctx.assessment_id, "SCHEMA_VALIDATION_FAILED", exc)
        return {"state": CombatState.HUMAN_REVIEW, "reason": str(exc)}
    except Exception as exc:
        breaker.record_failure()
        if breaker.opened:
            await pause_agent_route(ctx.assessment_id)
        await persist_failure(ctx.assessment_id, "PIPELINE_FAILED", exc)
        return {"state": CombatState.FAILED, "reason": str(exc)}
```

## 4. 异常熔断机制

| 场景 | 触发条件 | 处理策略 |
|---|---|---|
| Blueprint 生成超时 | Battlefield Agent 超过 15 秒 | 启用 `Fallback_Blueprint` |
| Agent JSON 非法 | JSON Schema / Pydantic 校验失败 | 重试 1 次，仍失败转人工复核 |
| 库外能力 ID | 输出 atom_id 不在白名单 | 拒绝落盘，转 `HUMAN_REVIEW` |
| X-RAG 请求风暴 | 60 秒内重复触发或超过 5 次 | 输出 NOOP，不调用大模型 |
| Judge 证据缺失 | score 无 evidence refs | 降低置信度或转人工 |
| 向量发布失败 | pgvector 写入失败 | 保留账本，标记待重算 |
| 搜索召回为空 | L1/L2/L3 均无结果 | 降级到 sparse sidecar 并记录低置信度 |

## 5. B 端检索路由

```mermaid
flowchart TD
    A["HR Query"] --> B["Query Parser Agent"]
    B --> C["job_requirement_profiles"]
    C --> D["Filter Gate"]
    D --> E["L1 vector(32) recall top200"]
    E --> F["L2 vector(128) recall top80"]
    F --> G["L3 vector(1024) + must-have top40"]
    D --> H["Sparse Text Sidecar"]
    E --> I["Weighted RRF"]
    F --> I
    G --> I
    H --> I
    I --> J["Top30"]
    J --> K["Fetch reranker_payload"]
    K --> L["Cross-Encoder rerank"]
    L --> M["Top3 + explanations"]
```

RRF 权重：

```text
final_rrf =
  0.15 * rrf_l1_32
+ 0.25 * rrf_l2_128
+ 0.40 * rrf_l3_1024
+ 0.20 * rrf_sparse_text
```

## 6. 关键验收点映射

| 验收项 | 落点 |
|---|---|
| Prompt 强约束 | `prompts/*.md` |
| 状态机与熔断 | 本文件第 2-4 节 |
| 报告 JSON Schema | `schemas/geek_certification_report.schema.json` |
| 新版 DDL | `sql/ddl.sql` |
| 平滑迁移 | `sql/migration.sql` |
| FastAPI 混合检索 | `search_pipeline.py` |
