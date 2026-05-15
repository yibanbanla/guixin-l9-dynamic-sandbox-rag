# 旧架构系统性缺陷审查

## 1. 审查结论

当前新 DDL、迁移脚本和混合检索链路已经把目标架构补齐，但旧系统本身的问题需要单独成文，方便评审者在只阅读 GitHub Repo 的情况下理解：这次重构不是局部加表或补索引，而是一次围绕出题、评分、能力资产、候选人画像和 B 端检索的系统性修复。

旧架构的核心缺陷可以概括为：

```text
静态题库
-> skills/sub_skills/dimensions 混合度量
-> 单次评分直接沉淀到 candidates 和若干结果表
-> skill_vector / resume_embedding / assessment_embedding 语义混用
-> B 端搜索在高维向量和文本标签之间做弱融合
```

这条链路在小规模演示阶段可以跑通，但在 L9 动态沙盒、可解释评分、亿级候选池召回和企业侧精确匹配场景下，会暴露不可审计、不可回放、不可稳定扩展的问题。

## 2. 旧 51 表的问题

旧库的 51 张业务表覆盖了用户、候选人、题库、面试、评分、支付、企业、报告、检索等完整闭环，但表结构是按功能持续堆叠出来的，不是按“能力证据 -> 能力账本 -> 能力快照 -> 检索资产”的主链路设计。

主要问题：

| 问题 | 影响 |
|---|---|
| 业务表和算法表边界不清 | `candidates`、`assessments`、`interview_*`、`candidate_*` 表之间职责重叠，评分结果、展示字段和检索资产混在一起 |
| 结果表多，过程账本少 | 可以看到最终分数，但难以追踪某个分数来自哪道题、哪段证据、哪个 Judge 版本 |
| 兼容字段长期成为主路径 | `skill_vector`、`assessment_embedding`、`resume_embedding` 等字段被索引化后容易被应用层直接依赖 |
| 缺少统一能力主键 | 旧表大量依赖 `sub_skill_id`、`dim_id`、文本技能名，无法稳定映射到 1024 原子能力 |
| 迁移风险不可局部隔离 | 表间引用复杂，直接替换旧字段容易同时影响面试、报告、搜索和企业侧流程 |

因此，新方案必须把旧表视为兼容层，而不是继续在旧表上追加更多语义字段。`sql/ddl.sql` 中的 `ability_library`、`ability_taxonomy_nodes`、`question_ability_scores`、`candidate_ability_contributions`、`candidate_ability_snapshots` 和 `candidate_vectors` 才是长期主路径。

## 3. 静态题库耦合

旧架构以 `question_bank`、`scenarios`、`interview_interactions` 等静态或半静态题目资产为核心，题目通常绑定到 `dimensions` 或 `sub_skills`，而不是绑定到可审计的原子能力组合。

缺陷：

- 题目难度、考察点和岗位上下文耦合在题库记录里，无法按候选人 DNA 和岗位需求动态生成战役。
- 同一道题在不同岗位下的能力权重不同，但旧模型缺少题目实例级的能力绑定快照。
- X-RAG 追问无法可靠继承原题的能力边界，容易产生库外能力或临时评分口径。
- 静态题库越大，维护成本越高，且难以证明题目覆盖了 1024 原子能力空间。

重构方向是用 `assessment_question_instances` 保存题目实例，用 `question_ability_bindings` 固化题目到原子能力的权重关系。题库可以保留为 fallback 或模板来源，但不能再作为评分和检索的事实源。

## 4. skills / sub_skills / dimensions 度量衡不统一

旧架构同时存在 `skills` 文本、`sub_skills` 子技能、`dimensions` 维度、`dimension_skill_rel` 关系、`candidate_current_skills`、`candidate_dimension_scores` 等多套口径。

这些对象的粒度不同：

| 对象 | 典型含义 | 问题 |
|---|---|---|
| `skills` 文本 | 展示或简历标签 | 易同义词漂移，不适合作为长期匹配标准 |
| `sub_skills` | 技能子项 | 有些是工具名，有些是能力动作，有些是领域名 |
| `dimensions` | 评估维度 | 偏报告解释，不一定能直接映射检索维度 |
| `candidate_dimension_scores` | 候选人维度分 | 是聚合结果，不是可追溯证据 |
| `candidate_current_skills` | 当前技能状态 | 混合了认证结果、展示状态和检索权重 |

度量衡不统一会导致两个后果：

1. 同一候选人的“Redis 能力”可能同时出现在文本技能、子技能、维度分和向量维度里，但分数不一致。
2. B 端搜索无法知道某个匹配结果是来自真实沙盒证据、简历自述、旧题库标签，还是人工运营字段。

新架构用 `ability_library(atom_id 1..1024)` 和三层 `ability_taxonomy_nodes(32/128/1024)` 统一度量衡。旧 `dimensions/sub_skills` 只通过迁移元数据映射到新能力树，不再作为长期事实源。

## 5. candidates 主表过重

旧 `candidates` 主表承担了过多职责：基础档案、求职偏好、可见性、并发状态、报告状态、简历向量、评估向量、技能向量等都集中在同一张表。

风险：

- 高频业务字段和低频算法资产共表，导致索引、锁和更新路径互相干扰。
- 向量字段体积大，且更新成本高，不适合和候选人基础资料一起频繁读写。
- 主表成为所有服务的默认读取入口，应用层容易绕过评分账本直接读取派生结果。
- 当 B 端检索、报告页、候选人后台同时访问主表时，性能优化目标相互冲突。

新方案把候选人基础资料保留在 `candidates`，把检索资产迁移到 `candidate_vectors`，把可解释能力状态迁移到 `candidate_ability_snapshots`，把每次评估贡献迁移到 `candidate_ability_contributions`。这样主表只做身份和业务状态锚点，不再承载算法事实。

## 6. 向量字段语义混乱

旧表中存在多个向量字段，例如 `skill_vector`、`assessment_embedding`、`resume_embedding`，但它们的语义边界不清：

| 字段 | 旧语义风险 |
|---|---|
| `resume_embedding` | 可能代表简历文本相似度，不等同于已验证能力 |
| `assessment_embedding` | 可能代表某次评估内容摘要，不等同于长期能力画像 |
| `skill_vector` | 可能混合技能标签、维度分和评估结果，不清楚每一维对应什么 |
| `capability_vector` 兼容字段 | 如果直接放在 `candidates`，容易再次变成主表重字段 |

向量字段一旦语义混乱，召回结果就无法解释。HR 看到候选人被命中，系统无法说明是因为简历提到了 Redis，还是沙盒里证明了 Redis 分布式锁，还是旧题库映射给了高分。

新架构要求：

- 简历文本 embedding 只能用于辅助召回或冷启动，不得冒充认证能力。
- 能力向量必须来自 `candidate_ability_snapshots`，并发布到 `candidate_vectors.ability_vec_32/128/1024`。
- 每个向量版本必须有 `vec_version`，并能追溯到能力库版本、评分版本和贡献账本。
- `candidates.skill_vector`、`candidates.capability_vector` 只能作为兼容字段，稳定后应降级或废弃。

## 7. 评分不可回放

旧评分链路更关注“当前分数是多少”，而不是“这个分数为什么存在、由谁生成、基于哪些证据、是否能重算”。

缺陷：

- 缺少题目实例、能力绑定、原始证据、Judge 版本、权重和贡献分的完整链路。
- 分数被聚合后覆盖到候选人当前状态，历史版本难以复算。
- 当能力库、岗位权重或评分模型升级时，旧结果无法按同一证据重新回放。
- 人工修正、AI 评分和客观规则评分没有统一账本，审计时难以区分来源。

新方案用以下链路修复：

```text
assessment_question_instances
-> question_ability_bindings
-> question_ability_scores
-> assessment_ability_aggregates
-> candidate_ability_contributions
-> candidate_ability_snapshots
-> candidate_vectors
```

其中 `question_ability_scores.evidence`、`grader_version`、`score_source` 和 `candidate_ability_contributions.version` 是可回放的关键字段。评分结果必须先进入账本，再生成快照和向量，不能由应用服务直接覆盖候选人向量。

## 8. 高维检索与亿级并发风险

旧方案如果直接用单个 1024 维向量对全库做粗召回，在候选人规模、岗位并发和查询复杂度提升后会遇到明显风险。

风险点：

- 1024 维稀疏向量存在维度诅咒，粗召回阶段直接使用会降低稳定性。
- 单层 HNSW 索引难以同时兼顾召回率、延迟、内存和在线更新成本。
- 亿级候选池下，全库向量召回不能承担所有过滤、排序和解释职责。
- 企业侧 query 如果只保留文本，不保存目标向量和解析权重，后续无法复盘搜索质量。
- RRF 和 rerank 如果拿过重 payload，会导致高并发下网络、数据库和模型侧同时放大。

新架构采用分层检索：

```text
Filter Gate
-> L1 ability_vec_32 粗召回
-> L2 ability_vec_128 中召回
-> L3 ability_vec_1024 精召回
-> Sparse Text Sidecar
-> Weighted RRF
-> Cross-Encoder rerank
```

并要求企业需求侧落入 `job_requirement_profiles`，保存 `target_vec_32/128/1024`、`ability_weights`、`must_have_abilities` 和 `llm_parse_payload`。这样每次搜索都能复盘“需求被解析成了什么能力目标”，而不是只留下不可解释的 query text。

## 9. 对 Task 3 的评审意义

Task 3 的 DDL 和迁移完整性只能证明“新结构能建起来、旧数据能迁过去”。本审查文档补充说明“为什么必须这么改”。

评审时建议按以下判断：

| 审查点 | 对应新设计 |
|---|---|
| 旧 51 表职责发散 | 新增能力主链路表，旧表作为兼容层 |
| 静态题库耦合 | 动态题目实例 + 题目能力绑定 |
| 度量衡不统一 | 1024 原子能力库 + 32/128/1024 能力树 |
| `candidates` 主表过重 | `candidate_vectors`、`candidate_ability_snapshots` 分离 |
| 向量语义混乱 | 明确三层能力向量与版本 |
| 评分不可回放 | 题目评分、聚合、贡献账本、快照分层 |
| 亿级检索风险 | L1/L2/L3 分层召回 + sparse sidecar + RRF + rerank |

因此，Task 3 不应被理解为“给旧库补几张表”，而应被理解为把旧系统从静态题库和混合标签匹配，升级为可审计、可回放、可扩展的动态沙盒能力检索底座。
