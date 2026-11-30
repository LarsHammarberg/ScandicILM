# SharePoint ILM – "Valid until" monitoring: tenant architecture

**Tenant:** ffcg1se.sharepoint.com · **Owner:** Tech Intelligence · **Version:** 1.0 (2026-11-27)

## 1. Goal

Find all **SharePoint news pages and documents** with a **"Valid until"** date that has already passed or will pass soon. Do this every day for the whole tenant, and make each finding something someone acts on:

- **Owners** are notified before content expires (90 / 30 / 7 days, then expired).
- **Governance** gets an ILM dashboard with volumes, hotspots, trends and owner backlog.
- **Records/compliance** can enforce disposition on content that stays expired after a grace period.

## 2. Architecture

```mermaid
flowchart LR
  subgraph Content["Content sites (all hubs / sites)"]
    D["Document libraries<br/>col: Valid until, ILM owner"]
    N["Site Pages (news)<br/>col: Valid until, ILM owner"]
  end
  CTG["Content Type Gallery<br/>'ILM Document' / 'ILM Page'<br/>(or 01-Provision-ILM.ps1)"] -. publishes columns .-> Content
  Content -- crawl --> IDX["Microsoft Search index<br/>ows_q_DATE_ValidUntil → RefinableDate00"]
  subgraph Azure["Azure (swedencentral)"]
    AA["Automation runbook ILM-Collect<br/>PowerShell 7.2 · daily 06:00<br/>system-assigned managed identity"]
  end
  IDX -- "Graph /search/query (KQL)" --> AA
  Content -. "fallback: Graph crawl" .-> AA
  subgraph Gov["Governance site /sites/ILM-Governance"]
    REG["List: ILM Register<br/>(1 row per item, upserted)"]
    SNAP["Folder: ILM Snapshots<br/>(daily CSV = history)"]
  end
  AA -- "Sites.Selected (write)" --> REG
  AA --> SNAP
  AA -- "Mail.Send (RBAC-scoped)" --> OWN["Owner digest e-mail"]
  REG --> PBI["Power BI: ILM dashboard"]
  SNAP --> PBI
  REG --> PA["Power Automate (optional)<br/>Teams adaptive card: Extend / Archive / Delete"]
  REG --> ENF["04-Enforce-ILMActions<br/>Purview retention label"]
```
![alt text](image.png)

### Components

| # | Component | Purpose | Implementation |
|---|---|---|---|
| 1 | Metadata model | One consistent date column on all libraries and Site Pages | Site columns `ValidUntil` (date only, indexed) and `ILMOwner` (person). Publish them from the **Content Type Gallery** (preferred) or with `01-Provision-ILM.ps1` |
| 2 | Search schema | Find matching items across the tenant with one query | Map crawled property → `RefinableDate00` (alias `ValidUntilDate`) |
| 3 | Collector | Finds items that are expired or due within 90 days, sets a status, decides who owns each item | `03-Collect-ExpiringContent.ps1`, Azure Automation, daily |
| 4 | ILM Register | Single source of truth and workflow state | SharePoint list on the governance site (`01-Provision-ILM.ps1 -ProvisionRegister`) |
| 5 | Snapshots | Trend history | Daily CSV in `ILM Snapshots` |
| 6 | Notification | Owner accountability | Built-in owner digest (only when the status changes), or a Power Automate approval card |
| 7 | Dashboard | Governance view | Power BI (`powerbi/ILM-Register.pq`, `ILM-Measures.dax`) |
| 8 | Enforcement | Disposition | `04-Enforce-ILMActions.ps1` → Purview retention label (WhatIf by default) |

## 3. Key design decisions

1. **Search first, crawl as a fallback.** One KQL query on a refinable date (`RefinableDate00>=1900-01-01 AND RefinableDate00<=<today+90> AND (IsDocument:1 OR PromotedState:2)`) covers every site in seconds. `PromotedState:2` = news. Search lags behind edits by minutes to hours, which is fine for a daily ILM job. `-Mode Crawl` walks sites, libraries and items through Graph. Use it to validate the search results and as a fallback while the schema mapping is not yet active.
2. **One internal name.** `"Valid until"` may already exist under different internal names (e.g. `ValidUntil`, `Validuntil`, `Giltig_x0020_till`). Run `00-Discover-ValidUntilColumns.ps1` first. Map **every** variant's crawled property to the same `RefinableDate00`.
3. **Least privilege.** The managed identity gets `Sites.Read.All` (read and search) plus `Sites.Selected` **write on the governance site only**. `Mail.Send` is scoped to one sender mailbox with Exchange **RBAC for Applications**. Enforcement needs write access to the content sites, so that is a separate, explicit decision.
4. **Owner resolution:** `ILM owner` → last editor → author → fallback recipient. The `Owner source` column shows where ownership is unclear ("Unowned items" KPI).
5. **Idempotent register.** The key is `GraphSiteId|ListId|ItemId`. An item that drops out of scope (date extended, item deleted) becomes `Resolved`. If it comes back, it is reopened. Owners are only notified again when the **status changes**, so nobody gets daily spam.
6. **App-only search needs a region** (`SearchRegion` in config, e.g. `EUR`). Check the tenant's data location in the Microsoft 365 admin center (Settings › Org settings › Organization profile › Data location).

## 4. Deployment runbook

| Step | Action | Who |
|---|---|---|
| 1 | Edit `scripts/ilm-config.json` (tenant ID, region, register site, sender mailbox) | ILM admin |
| 2 | `00-Discover-ValidUntilColumns.ps1` – inventory existing "Valid until" columns and their internal names | SharePoint admin |
| 3 | **Search schema** (SharePoint admin center › More features › Search › Manage Search Schema): map `ows_q_DATE_ValidUntil` (site column) **and** `ows_ValidUntil` (list column), plus any variant found in step 2, to `RefinableDate00`, alias `ValidUntilDate`. Map `ows_ILMOwner` to the owner property if you use a refinable string instead of `ILMOwnerOWSUSER`. A crawled property only appears after content with a value has been crawled. Allow up to 24 h, or reindex the libraries (Library settings › Advanced › Reindex) | SharePoint admin |
| 4 | Create the communication site `/sites/ILM-Governance`, then run `01-Provision-ILM.ps1 -ProvisionRegister` (plus `-SiteUrls`/`-SitesCsv` for content sites, unless you use the Content Type Gallery) | SharePoint admin |
| 5 | `05-Deploy-AzureAutomation.ps1` – Automation account, managed identity, runbook, daily schedule, `ILM-Config` variable | Azure admin |
| 6 | `02-Grant-Permissions.ps1 -ServicePrincipalObjectId <MI id> [-IncludeMailSend]` | Global / Privileged Role admin |
| 7 | Test: `03-Collect-ExpiringContent.ps1 -NoRegister -CsvOut test.csv`, once in each mode, and compare the two | ILM admin |
| 8 | Power BI: load the queries in `powerbi/`, add the measures, publish, schedule refresh at 07:00 | BI |
| 9 | (Optional) Purview: create and publish the retention label "ILM - Expired content" with disposition review, then pilot `04-Enforce-ILMActions.ps1` in WhatIf mode | Compliance |

## 5. ILM dashboard (Power BI) – suggested layout

| Page | Visuals |
|---|---|
| **Overview** | KPI cards: Open items, Expired, Due in 7 days, Due in 30 days, Expired %, Unowned items · stacked bar of Band by Content kind · trend line (Snapshots: expired per day) |
| **Hotspots** | Matrix Site × Band · Top 15 sites by expired · treemap by File type |
| **Owners** | Table Owner email × (Expired, Due in 30 d, Avg days overdue) · filter Owner source = Fallback |
| **News** | News pages that are expired or due, with links (the "Item URL" column as Web URL) |
| **Work list** | Detail table with links, Review state slicer; drill-through from all pages |

Use row-level security on `Owner email = USERPRINCIPALNAME()` for an "owner" role so owners only see their own items.

## 6. Operations

- **Schedule:** collector daily at 06:00 Europe/Stockholm, Power BI refresh at 07:00.
- **Monitoring:** Automation job failure alert (Azure Monitor alert on failed jobs). The run writes status counts to the job output.
- **Throttling:** the scripts honour Graph `429/503` with `Retry-After`. Search mode makes about 1 call per 200 hits.
- **Owner actions:** move the date forward on the item (the item becomes Resolved on the next run), or set **Review state** in the register (`Extended`, `Exception approved`, `Archived`, `Deleted`).
- **Lightweight alternatives:** SharePoint's built-in *Automate › Set a reminder* on a date column (per library, no central overview), or a scheduled Copilot prompt that reports a weekly summary of the register.

## 7. Files

| File | Purpose |
|---|---|
| `scripts/ilm-config.json` | Central configuration |
| `scripts/ILM.Common.psm1` | Graph auth, retry, paging and helper functions |
| `scripts/00-Discover-ValidUntilColumns.ps1` | Inventory of existing "Valid until" columns |
| `scripts/01-Provision-ILM.ps1` | Columns, indexing, views, register list, snapshot folder (PnP) |
| `scripts/02-Grant-Permissions.ps1` | Least-privilege Graph permissions for the managed identity |
| `scripts/03-Collect-ExpiringContent.ps1` | Daily collector (Search/Crawl) → register, snapshot, digests |
| `scripts/04-Enforce-ILMActions.ps1` | Optional retention-label enforcement (WhatIf by default) |
| `scripts/05-Deploy-AzureAutomation.ps1` | Azure Automation deployment and schedule |
| `powerbi/ILM-Register.pq` | Power Query for the register and snapshots |
| `powerbi/ILM-Measures.dax` | Dashboard measures |

**Prerequisites:** PowerShell 7.2+, `Microsoft.Graph.Authentication`, `Microsoft.Graph.Applications` (permission step), `PnP.PowerShell` 2.x with your own Entra app registration, `Az.Accounts`/`Az.Automation`/`Az.Resources`, `ExchangeOnlineManagement` (only for the scoped Mail.Send setup).
