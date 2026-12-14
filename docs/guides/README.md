# Guides: how the platform works

`docs/notes.md` tells **what was done and why**, in the order it happened. `docs/eks-jogosultsagok.md` is the
theory (in Hungarian; the `md X.Y` references in code comments point to its chapters). The guides here answer a
third question: **how does one technology fit together in this repository, and how do I check that it works?**

One file per technology. Every guide follows the same structure:

1. **The problem**: what it solves.
2. **The pieces**: a table of every part and where it lives in this repository.
3. **The picture**: a diagram.
4. **The code**: excerpts from our own files, with their paths.
5. **Step by step**: what happens, in order.
6. **Check it**: commands and the output to expect.
7. **When it fails**: common errors and what they mean.
8. **More**: the matching phase in `docs/notes.md` and chapters in `docs/eks-jogosultsagok.md`.

## The guides

| Guide                    | Covers                                                                                     | Status      |
| ------------------------ | ------------------------------------------------------------------------------------------ | ----------- |
| [scripts.md](scripts.md) | `scripts/`: the shared library, setup, build, test, teardown                               | in progress |
| iam.md                   | trust vs permission policies, GitHub OIDC, the `pod-identity-role` and `node-role` modules | planned     |
| gateway-api.md           | from the LB Controller to an HTTPRoute: every piece of the traffic path                    | planned     |
| karpenter.md             | node role, access entry, interruption queue, controller, NodePool, EC2NodeClass            | planned     |
| github-actions.md        | events, jobs, permissions, OIDC, environments, the three workflows                         | planned     |
| gitops.md                | Argo CD (phase 7)                                                                          | planned     |
| cost-guardian.md         | budgets, anomaly detection, the leftover check, the AI summary (phase 8)                   | planned     |
| observability.md         | Prometheus, Grafana, Alertmanager, Loki (phase 9)                                          | planned     |
| ai.md                    | LLM access (Bedrock, Anthropic API), MCP, safety rules for AI in infrastructure            | planned     |
