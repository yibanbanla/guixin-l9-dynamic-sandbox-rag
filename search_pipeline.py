from __future__ import annotations

import math
import re
import uuid
from dataclasses import dataclass
from typing import Dict, Iterable, List, Optional

from fastapi import FastAPI
from pydantic import BaseModel, Field


RRF_K = 60
LAYER_WEIGHTS = {
    "l1_32": 0.15,
    "l2_128": 0.25,
    "l3_1024": 0.40,
    "sparse_text": 0.20,
}


class SearchRequest(BaseModel):
    query: str = Field(
        default="需要一个能在高并发下处理 Redis 分布式死锁的后端，不限语言",
        min_length=1,
    )
    top_k: int = Field(default=3, ge=1, le=20)
    filters: Dict[str, str | int | bool] = Field(default_factory=dict)


class ParsedQuery(BaseModel):
    extracted_tags: List[str]
    target_vec_32: List[float]
    target_vec_128: List[float]
    target_vec_1024: List[float]
    must_have_abilities: List[int]
    nice_to_have_abilities: List[int]


class CandidateResult(BaseModel):
    candidate_id: str
    display_name: str
    final_score: float
    rrf_score: float
    rerank_score: float
    matched_tags: List[str]
    verified_skills: List[str]
    explanation: str


class SearchResponse(BaseModel):
    search_session_id: str
    parsed_query: ParsedQuery
    recall_debug: Dict[str, int]
    top_candidates: List[CandidateResult]


@dataclass(frozen=True)
class Candidate:
    candidate_id: str
    display_name: str
    tags: tuple[str, ...]
    ability_vec_32: tuple[float, ...]
    ability_vec_128: tuple[float, ...]
    ability_vec_1024: tuple[float, ...]
    reranker_payload: str
    city: str
    years: int
    is_remote_ok: bool


@dataclass(frozen=True)
class RecallItem:
    candidate_id: str
    rank: int
    score: float
    source: str


def _sparse_vector(size: int, values: Dict[int, float]) -> List[float]:
    vector = [0.0] * size
    for one_based_index, value in values.items():
        if 1 <= one_based_index <= size:
            vector[one_based_index - 1] = value
    return vector


def _cosine_similarity(left: Iterable[float], right: Iterable[float]) -> float:
    left_list = list(left)
    right_list = list(right)
    dot = sum(a * b for a, b in zip(left_list, right_list))
    left_norm = math.sqrt(sum(a * a for a in left_list))
    right_norm = math.sqrt(sum(b * b for b in right_list))
    if left_norm == 0 or right_norm == 0:
        return 0.0
    return dot / (left_norm * right_norm)


def _mock_candidates() -> List[Candidate]:
    rows = [
        (
            "陈启",
            ("Go", "Redis", "高并发", "Distributed Lock", "Kubernetes"),
            {4: 0.88, 8: 0.77, 17: 0.82},
            {18: 0.91, 39: 0.84, 72: 0.79},
            {145: 0.92, 146: 0.86, 201: 0.81, 410: 0.78},
            "候选人在 Go RPC 残缺工程中定位 Redis 分布式锁悬挂问题，提交幂等释放、超时控制和降级策略，通过基础并发测试。",
            "上海",
            7,
            True,
        ),
        (
            "林澈",
            ("Python", "FastAPI", "PostgreSQL", "pgvector", "RAG"),
            {5: 0.84, 13: 0.76, 20: 0.72},
            {22: 0.79, 55: 0.82, 91: 0.75},
            {145: 0.42, 301: 0.84, 512: 0.88, 700: 0.81},
            "候选人熟悉 FastAPI、PostgreSQL 与 pgvector，能搭建 RAG 检索链路，但 Redis 分布式锁实战证据较弱。",
            "杭州",
            6,
            True,
        ),
        (
            "周闻",
            ("Java", "Redis", "高并发", "MySQL", "JVM"),
            {4: 0.81, 8: 0.73, 19: 0.74},
            {18: 0.78, 40: 0.75, 73: 0.70},
            {145: 0.74, 146: 0.72, 220: 0.76, 350: 0.77},
            "候选人在 Java 秒杀系统中处理 Redis 热 key 与锁竞争，能解释过期时间和重试退避，但故障切换设计不完整。",
            "深圳",
            8,
            False,
        ),
        (
            "许岚",
            ("Go", "Etcd", "Kubernetes", "微服务", "可观测性"),
            {4: 0.74, 10: 0.82, 23: 0.80},
            {18: 0.70, 44: 0.86, 86: 0.83},
            {145: 0.51, 201: 0.79, 420: 0.87, 430: 0.84},
            "候选人擅长 Kubernetes 与 Etcd 协调场景，能完成微服务可观测性改造；Redis 锁经验来自类比迁移。",
            "北京",
            9,
            True,
        ),
        (
            "沈砚",
            ("Rust", "高并发", "内存安全", "系统编程"),
            {4: 0.76, 9: 0.83, 28: 0.80},
            {19: 0.82, 64: 0.84, 77: 0.73},
            {146: 0.78, 260: 0.88, 301: 0.80, 610: 0.82},
            "候选人具备 Rust 高并发与内存安全经验，能解释锁竞争与无锁队列；Redis 生产故障证据不足。",
            "上海",
            5,
            True,
        ),
    ]

    candidates: List[Candidate] = []
    namespace = uuid.UUID("11111111-1111-1111-1111-111111111111")
    for row in rows:
        name, tags, v32, v128, v1024, payload, city, years, remote = row
        candidates.append(
            Candidate(
                candidate_id=str(uuid.uuid5(namespace, name)),
                display_name=name,
                tags=tags,
                ability_vec_32=tuple(_sparse_vector(32, v32)),
                ability_vec_128=tuple(_sparse_vector(128, v128)),
                ability_vec_1024=tuple(_sparse_vector(1024, v1024)),
                reranker_payload=payload,
                city=city,
                years=years,
                is_remote_ok=remote,
            )
        )
    return candidates


def parse_query(query: str) -> ParsedQuery:
    tag_rules = {
        "Redis": ["redis", "Redis"],
        "高并发": ["高并发", "并发", "高吞吐"],
        "死锁": ["死锁", "锁悬挂", "分布式锁"],
        "Go": ["go", "golang", "Go", "Golang"],
        "PostgreSQL": ["postgres", "PostgreSQL", "pgvector"],
        "RAG": ["rag", "RAG", "检索增强"],
    }
    lower_query = query.lower()
    tags = []
    for tag, needles in tag_rules.items():
        if any(needle.lower() in lower_query for needle in needles):
            tags.append(tag)

    if "Redis" in tags or "死锁" in tags:
        must_have = [145]
        nice_to_have = [146, 201]
    elif "PostgreSQL" in tags or "RAG" in tags:
        must_have = [512]
        nice_to_have = [301, 700]
    else:
        must_have = [301]
        nice_to_have = [201]

    target_vec_32 = _sparse_vector(32, {4: 0.9, 8: 0.7, 17: 0.6})
    target_vec_128 = _sparse_vector(128, {18: 0.9, 39: 0.8, 72: 0.65})
    target_vec_1024 = _sparse_vector(
        1024,
        {atom: score for atom, score in zip(must_have + nice_to_have, [0.95, 0.75, 0.68])},
    )
    return ParsedQuery(
        extracted_tags=tags,
        target_vec_32=target_vec_32,
        target_vec_128=target_vec_128,
        target_vec_1024=target_vec_1024,
        must_have_abilities=must_have,
        nice_to_have_abilities=nice_to_have,
    )


def apply_filters(candidates: List[Candidate], filters: Dict[str, str | int | bool]) -> List[Candidate]:
    filtered = candidates
    if city := filters.get("city"):
        filtered = [candidate for candidate in filtered if candidate.city == city]
    if filters.get("remote_only"):
        filtered = [candidate for candidate in filtered if candidate.is_remote_ok]
    if min_years := filters.get("min_years"):
        filtered = [candidate for candidate in filtered if candidate.years >= int(min_years)]
    return filtered


def _rank_by_score(rows: List[tuple[Candidate, float]], source: str, limit: int) -> List[RecallItem]:
    ordered = sorted(rows, key=lambda row: row[1], reverse=True)[:limit]
    return [
        RecallItem(
            candidate_id=candidate.candidate_id,
            rank=index + 1,
            score=round(score, 6),
            source=source,
        )
        for index, (candidate, score) in enumerate(ordered)
        if score > 0
    ]


def mock_rpc_l1_vec32(parsed: ParsedQuery, candidates: List[Candidate], limit: int = 200) -> List[RecallItem]:
    rows = [
        (candidate, _cosine_similarity(parsed.target_vec_32, candidate.ability_vec_32))
        for candidate in candidates
    ]
    return _rank_by_score(rows, "l1_32", limit)


def mock_rpc_l2_vec128(
    parsed: ParsedQuery,
    candidates: List[Candidate],
    candidate_ids: List[str],
    limit: int = 80,
) -> List[RecallItem]:
    allowed = set(candidate_ids)
    rows = [
        (candidate, _cosine_similarity(parsed.target_vec_128, candidate.ability_vec_128))
        for candidate in candidates
        if candidate.candidate_id in allowed
    ]
    return _rank_by_score(rows, "l2_128", limit)


def mock_rpc_l3_vec1024(
    parsed: ParsedQuery,
    candidates: List[Candidate],
    candidate_ids: List[str],
    limit: int = 40,
) -> List[RecallItem]:
    allowed = set(candidate_ids)
    must_have_indexes = [atom_id - 1 for atom_id in parsed.must_have_abilities]
    rows = []
    for candidate in candidates:
        if candidate.candidate_id not in allowed:
            continue
        cosine = _cosine_similarity(parsed.target_vec_1024, candidate.ability_vec_1024)
        must_have_boost = sum(candidate.ability_vec_1024[index] for index in must_have_indexes) / max(
            1, len(must_have_indexes)
        )
        score = (0.75 * cosine) + (0.25 * must_have_boost)
        rows.append((candidate, score))
    return _rank_by_score(rows, "l3_1024", limit)


def mock_sparse_text_sidecar(
    parsed: ParsedQuery,
    candidates: List[Candidate],
    covered_candidate_ids: List[str],
    limit: int = 60,
) -> List[RecallItem]:
    covered = set(covered_candidate_ids)
    query_tags = set(parsed.extracted_tags)
    rows = []
    for candidate in candidates:
        overlap = query_tags.intersection(candidate.tags)
        payload_hits = sum(
            1
            for tag in query_tags
            if re.search(re.escape(tag), candidate.reranker_payload, flags=re.IGNORECASE)
        )
        score = len(overlap) + (0.5 * payload_hits)
        if candidate.candidate_id in covered:
            score *= 0.35
        rows.append((candidate, score))
    return _rank_by_score(rows, "sparse_text", limit)


def weighted_rrf(recall_groups: Dict[str, List[RecallItem]], top_n: int = 30) -> List[tuple[str, float, Dict[str, float]]]:
    fused: Dict[str, float] = {}
    breakdown: Dict[str, Dict[str, float]] = {}

    for source, items in recall_groups.items():
        weight = LAYER_WEIGHTS[source]
        for item in items:
            contribution = weight * (1.0 / (RRF_K + item.rank))
            fused[item.candidate_id] = fused.get(item.candidate_id, 0.0) + contribution
            breakdown.setdefault(item.candidate_id, {})[source] = contribution

    ordered = sorted(fused.items(), key=lambda pair: pair[1], reverse=True)[:top_n]
    return [(candidate_id, score, breakdown[candidate_id]) for candidate_id, score in ordered]


def mock_cross_encoder_rerank(query: str, candidate: Candidate, rrf_score: float, parsed: ParsedQuery) -> float:
    query_terms = set(re.findall(r"[\w\u4e00-\u9fff]+", query.lower()))
    payload_terms = set(re.findall(r"[\w\u4e00-\u9fff]+", candidate.reranker_payload.lower()))
    lexical_overlap = len(query_terms.intersection(payload_terms)) / max(1, len(query_terms))
    tag_overlap = len(set(parsed.extracted_tags).intersection(candidate.tags)) / max(1, len(parsed.extracted_tags))
    return round((0.55 * lexical_overlap) + (0.30 * tag_overlap) + (0.15 * min(1.0, rrf_score * 100)), 6)


def run_search_pipeline(request: SearchRequest) -> SearchResponse:
    all_candidates = _mock_candidates()
    parsed = parse_query(request.query)
    filtered = apply_filters(all_candidates, request.filters)

    l1 = mock_rpc_l1_vec32(parsed, filtered)
    l1_ids = [item.candidate_id for item in l1]

    l2 = mock_rpc_l2_vec128(parsed, filtered, l1_ids)
    l2_ids = [item.candidate_id for item in l2]

    l3 = mock_rpc_l3_vec1024(parsed, filtered, l2_ids)
    covered_ids = list({*l1_ids, *l2_ids, *(item.candidate_id for item in l3)})

    sparse = mock_sparse_text_sidecar(parsed, filtered, covered_ids)
    fused = weighted_rrf(
        {
            "l1_32": l1,
            "l2_128": l2,
            "l3_1024": l3,
            "sparse_text": sparse,
        },
        top_n=30,
    )

    candidates_by_id = {candidate.candidate_id: candidate for candidate in filtered}
    reranked = []
    for candidate_id, rrf_score, breakdown in fused:
        candidate = candidates_by_id[candidate_id]
        rerank_score = mock_cross_encoder_rerank(request.query, candidate, rrf_score, parsed)
        final_score = round((0.45 * min(1.0, rrf_score * 100)) + (0.55 * rerank_score), 6)
        matched_tags = sorted(set(parsed.extracted_tags).intersection(candidate.tags))
        reranked.append(
            CandidateResult(
                candidate_id=candidate.candidate_id,
                display_name=candidate.display_name,
                final_score=final_score,
                rrf_score=round(rrf_score, 6),
                rerank_score=rerank_score,
                matched_tags=matched_tags,
                verified_skills=list(candidate.tags),
                explanation=(
                    f"L1/L2/L3/Text RRF={round(rrf_score, 6)}; "
                    f"rerank={rerank_score}; matched={','.join(matched_tags) or 'none'}"
                ),
            )
        )

    top_candidates = sorted(reranked, key=lambda item: item.final_score, reverse=True)[: request.top_k]
    return SearchResponse(
        search_session_id=str(uuid.uuid4()),
        parsed_query=parsed,
        recall_debug={
            "filter_gate": len(filtered),
            "l1_32": len(l1),
            "l2_128": len(l2),
            "l3_1024": len(l3),
            "sparse_text": len(sparse),
            "rrf_top": len(fused),
        },
        top_candidates=top_candidates,
    )


app = FastAPI(title="Guixin L9 Hybrid Search Pipeline", version="1.0.0")


@app.get("/health")
async def health() -> Dict[str, str]:
    return {"status": "ok"}


@app.post("/search", response_model=SearchResponse)
async def search(request: SearchRequest) -> SearchResponse:
    return run_search_pipeline(request)


if __name__ == "__main__":
    response = run_search_pipeline(SearchRequest())
    print(response.model_dump_json(indent=2))
