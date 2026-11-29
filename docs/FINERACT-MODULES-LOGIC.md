# Apache Fineract — Logic hoạt động các module

Tài liệu mô tả **modular monolith** Fineract như đang dùng trên NPD (`npd-fineract` / `dev-k8s`): nhiều Gradle module, **một process** (`fineract-server`), **một schema nghiệp vụ** theo tenant.

Liên quan: [NPD-FINERACT-HANDOFF.md](./NPD-FINERACT-HANDOFF.md) · repo app `kevinram164/npd-fineract`.

---

## 1. Bức tranh tổng thể

Fineract **không** phải microservices runtime. Các module là **JAR domain** được `fineract-provider` lắp vào một Spring Boot / Jersey app.

```mermaid
flowchart TB
  subgraph Clients["Clients"]
    UI["Mifos Web UI<br/>npd-mifos.co"]
    BOT["Ecosystem bot<br/>volume / BPM"]
    API["REST clients"]
  end

  subgraph Edge["Edge NPD"]
    LB["f5-lb 10.100.1.100"]
    ING["Ingress haproxy<br/>npd-fineract.co"]
  end

  subgraph Pod["Pod fineract-server — 1 JVM"]
    PROV["fineract-provider<br/>REST + Security + Wiring"]
    CORE["fineract-core"]
    SAV["fineract-savings"]
    LOAN["fineract-loan"]
    XFER["fineract-account-transfer"]
    ACC["fineract-accounting"]
    COB["fineract-cob"]
    CMD["fineract-command*"]
    PROV --> CORE & SAV & LOAN & XFER & ACC & COB & CMD
  end

  DB[(PostgreSQL<br/>fineract_tenants<br/>fineract_default)]

  UI --> LB --> ING --> PROV
  BOT --> LB
  API --> LB
  PROV --> DB
```

| Khái niệm | Ý nghĩa |
|-----------|---------|
| **Module Gradle** | Biên dịch / ownership code (loan ≠ savings) |
| **Deploy unit** | Vẫn 1 Deployment Kubernetes |
| **Bounded context** | Loan / Savings / Transfer / Accounting — tách **logic**, chung **TX & DB** |

---

## 2. Bản đồ module (catalog)

```mermaid
mindmap
  root((Fineract))
    Platform
      fineract-core
      fineract-security
      fineract-validation
      fineract-provider
      fineract-war
    Command
      fineract-command
      command-jdbc
      command-audit
      command-async
      command-disruptor
    Portfolio
      fineract-savings
      fineract-loan
      loan-origination
      progressive-loan
      working-capital-loan
      fineract-shares
      account-transfer
    Ledger
      fineract-accounting
      fineract-charge
      fineract-tax
      fineract-rates
      fineract-fund
    Org / ops
      fineract-branch
      fineract-cob
      fineract-document
      fineract-report
      fineract-investor
    Tooling
      fineract-client
      fineract-avro-schemas
      querydsl
```

### 2.1 Platform & hạ tầng

| Module | Vai trò |
|--------|---------|
| **fineract-core** | Client, office, staff, config, business date, filters (`RequestResponseFilter`, correlation), payment detail, shared API helpers |
| **fineract-security** | AuthN/Z, tenant-aware filters, basic/JWT/OIDC hooks |
| **fineract-validation** | Constraint / validation helpers |
| **fineract-provider** | **Assembly**: Jersey resources, Spring Security chain, wiring mọi domain service → artifact chạy được |
| **fineract-war** | Packaging WAR (nếu dùng) |

### 2.2 Command processing (ghi)

| Module | Vai trò |
|--------|---------|
| **fineract-command** | Pipeline lệnh mới (type-safe, song song legacy) |
| **command-jdbc / audit / async / disruptor** | Persist command, audit, async, disruptor transport |

Luồng ghi **cổ điển** (vẫn chiếm phần lớn API portfolio):

```mermaid
sequenceDiagram
  participant C as Client/Bot
  participant R as Jersey API Resource
  participant CW as CommandWrapperBuilder
  participant SCP as SynchronousCommandProcessingService
  participant H as Command handler
  participant S as WritePlatformService
  participant DB as PostgreSQL

  C->>R: POST /api/v1/... + JSON
  R->>CW: wrap entity + action + json
  CW->>SCP: logCommandSource
  SCP->>SCP: idempotency / permission / audit
  SCP->>H: route theo action
  H->>S: business method
  S->>DB: @Transactional JPA
  DB-->>S: OK
  S-->>C: CommandProcessingResult (resourceId…)
```

### 2.3 Portfolio (sản phẩm)

| Module | Entity / API chính | Logic cốt lõi |
|--------|-------------------|---------------|
| **fineract-savings** | `m_savings_account`, `/savingsaccounts` | Mở TK, approve, activate, deposit, withdraw, interest |
| **fineract-loan** | `m_loan`, `/loans` | Apply → approve → disburse → repay / foreclosure |
| **loan-origination** | Bổ sung luồng origination | Tách concern khởi tạo khoản vay |
| **progressive-loan** / **working-capital-loan** | Biến thể sản phẩm | Schedule / quy tắc riêng |
| **fineract-shares** | Cổ phần / share account | Tương tự portfolio khác |
| **fineract-account-transfer** | `m_account_transfer_*`, `/accounttransfers` | Chuyển giữa savings↔savings, savings↔loan |

### 2.4 Ledger & định giá

| Module | Logic |
|--------|--------|
| **fineract-accounting** | Journal entries, GL accounts, mapping sản phẩm → bút toán |
| **fineract-charge** | Phí gắn loan/savings |
| **fineract-tax** | Thuế |
| **fineract-rates** | Lãi suất / rate tables |
| **fineract-fund** | Quỹ giải ngân |

### 2.5 Tổ chức & vận hành

| Module | Logic |
|--------|--------|
| **fineract-branch** | Chi nhánh / office hierarchy mở rộng |
| **fineract-cob** | Close of Business — job ngày, accrual, trạng thái cuối ngày |
| **fineract-document** | Đính kèm tài liệu |
| **fineract-report** | Báo cáo |
| **fineract-investor** | Investor / secondary market (nếu bật) |

---

## 3. Luồng request xuyên module (1 pod)

```mermaid
flowchart LR
  subgraph Ingress
    A[HTTP + headers<br/>X-Correlation-ID<br/>X-Business-Flow<br/>traceparent]
  end

  subgraph Filters["Security filter chain"]
    T[TenantAware auth]
    B[BusinessDateFilter]
    RR[RequestResponseFilter<br/>log + metric domain]
    CORR[CorrelationHeaderFilter<br/>MDC]
  end

  subgraph Domain
    API[Jersey Resource]
    W[WritePlatformService]
    D[Domain aggregate<br/>Loan / SavingsAccount]
    ACC2[Accounting bridge]
  end

  A --> T --> B --> RR --> CORR --> API --> W --> D
  W --> ACC2
```

**NPD observability (cùng pod, tách “luồng” bằng tag):**

| Tag / prefix | Nguồn |
|--------------|--------|
| `[loan]` `[transfer]` `[savings]` | `RequestResponseFilter.classifyDomain` |
| `flow=txn.transfer` / `bpm.loan.*` | Header bot / client |
| `[transfer] SUCCESS … A → B` | `BusinessTxnLogger` (cần image mới) |
| Metric `fineract_http_server_requests_*` | Path thật (tránh `uri=UNKNOWN` của Jersey) |

---

## 4. Client & tổ chức (fineract-core)

```mermaid
flowchart TB
  OFFICE[Office / Branch]
  CLIENT[Client Person/Entity]
  STAFF[Staff]
  SAVP[Savings Product]
  LOANP[Loan Product]

  OFFICE --> CLIENT
  STAFF --> CLIENT
  CLIENT --> SA[Savings Account]
  CLIENT --> LN[Loan Account]
  SAVP --> SA
  LOANP --> LN
```

**Onboard (BPM B1 trên NPD bot):**

1. `POST /clients` (legalFormId, activate)
2. `POST /savingsaccounts` → approve → activate  
3. Optional deposit khởi tạo  

State bot: `clients.json` (`client_id`, `savings_id`, `loan_id`).

---

## 5. Savings — logic vòng đời

```mermaid
stateDiagram-v2
  [*] --> Submitted: submit
  Submitted --> Approved: approve
  Approved --> Active: activate
  Active --> Active: deposit / withdraw
  Active --> Closed: close
  Closed --> [*]
```

**Ghi có tiền:**

```mermaid
sequenceDiagram
  participant API as SavingsAccountsApi
  participant W as SavingsAccountWritePlatformService
  participant D as SavingsAccountDomainService
  participant A as SavingsAccount entity
  participant J as Accounting

  API->>W: deposit / withdrawal command
  W->>D: handleDeposit / handleWithdrawal
  D->>A: cập nhật balance + SavingsAccountTransaction
  D->>J: journal (nếu product bật accounting)
```

Module: **fineract-savings** (+ accounting). Volume NPD: `txn.deposit` / `txn.withdraw`.

---

## 6. Loan — logic vòng đời

```mermaid
stateDiagram-v2
  [*] --> Submitted: apply
  Submitted --> Approved: approve
  Approved --> Active: disburse
  Active --> Active: repay
  Active --> Closed: pay-off / write-off
  Closed --> [*]
  Submitted --> Rejected: reject
```

**Origination (BPM B2):**

```mermaid
sequenceDiagram
  participant Bot
  participant Loans as /loans
  participant LS as Loan write services
  participant Sav as Savings optional
  participant Acc as Accounting

  Bot->>Loans: apply
  Bot->>Loans: approve
  Bot->>Loans: disburse
  Loans->>LS: tạo schedule + giải ngân
  LS->>Sav: có thể credit savings (tùy product)
  LS->>Acc: bút toán giải ngân
```

**Repay (BPM B3):** `POST /loans/{id}/transactions?command=repayment` → cập nhật schedule + journal.

Module: **fineract-loan** (+ origination / progressive / WCL nếu product đó).

---

## 7. Account transfer — giao cắt module (điểm quan trọng)

Transfer **không** nằm trong một silo: orchestrate **savings + loan** trong **một `@Transactional`**.

```mermaid
flowchart TB
  API["POST /accounttransfers"]
  XW["AccountTransfersWritePlatformServiceImpl<br/>fineract-provider + account-transfer"]

  API --> XW

  subgraph SameTX["Cùng transaction DB"]
    W["handleWithdrawal fromSavings"]
    Dep["handleDeposit toSavings<br/>HOẶC makeRepayment toLoan"]
    Det["AccountTransferDetails + Transaction rows"]
    W --> Dep --> Det
  end

  XW --> SameTX
  SameTX --> SAV["fineract-savings"]
  SameTX --> LOAN["fineract-loan"]
  SameTX --> ACC["fineract-accounting"]
```

**Các kiểu chính:**

| From → To | Hành vi |
|-----------|---------|
| Savings → Savings | Rút A + nộp B + transfer detail |
| Savings → Loan | Rút savings + repayment loan |
| Loan → Savings | Refund/overpay → deposit savings |

Đây là lý do **không tách loan-service / transfer-service** nhẹ nhàng: mất atomicity nếu chia process/DB.

Volume NPD: `txn.transfer` + `transferDescription` (FT `ECO-V1-…`).

---

## 8. Accounting — sổ cái

```mermaid
flowchart LR
  EVT[Portfolio event<br/>deposit / disburse / transfer]
  BRIDGE[Accounting bridge / processor]
  JE[Journal Entry]
  GL[GL Accounts]

  EVT --> BRIDGE --> JE --> GL
```

- Product cấu hình **cash / accrual** và mapping GL.  
- Mọi biến động tiền “đúng sổ” đi qua **fineract-accounting**, không phải service riêng lúc runtime.  
- COB (**fineract-cob**) chạy job cuối ngày: interest, accrual, trạng thái ngày.

```mermaid
flowchart TB
  BD[Business Date]
  COB[COB jobs]
  LOAN[Loan accrual / overdue]
  SAV[Savings interest post]
  ACC[Journal / close books]

  BD --> COB
  COB --> LOAN & SAV & ACC
```

---

## 9. Multi-tenant & business date

```mermaid
flowchart TB
  REQ[Request + tenant header]
  TAF[TenantAware filter]
  DS[Datasource per tenant]
  CFG[Global config<br/>enable-business-date]
  BD[BUSINESS_DATE]

  REQ --> TAF --> DS
  TAF --> CFG
  CFG --> BD
  BD --> VAL[Validate txn date<br/>not in future]
```

Trên NPD lab:

- Tenant `default` → DB `fineract_default`.  
- Bot +07 vs pod UTC từng gây `date in the future` — ecosystem dùng UTC / business date; chart có `TZ=Asia/Ho_Chi_Minh`.

---

## 10. Ánh xạ kịch bản synthetic NPD → module

```mermaid
flowchart LR
  subgraph Volume
    V1[txn.transfer] --> XT[account-transfer + savings]
    V2[txn.deposit] --> S1[savings]
    V3[txn.withdraw] --> S2[savings]
  end

  subgraph BPM
    B1[bpm.client.onboard] --> C[core client + savings]
    B2[bpm.loan.origination] --> L1[loan]
    B3[bpm.loan.repay] --> L2[loan + accounting]
  end
```

| Flow header | Module chính | API |
|-------------|--------------|-----|
| `txn.transfer` | account-transfer, savings | `/accounttransfers` |
| `txn.deposit` / `txn.withdraw` | savings | `/savingsaccounts/{id}/transactions` |
| `bpm.client.onboard` | core, savings | `/clients`, `/savingsaccounts` |
| `bpm.loan.origination` | loan | `/loans` (+ commands) |
| `bpm.loan.repay` | loan, accounting | `/loans/{id}/transactions` |

---

## 11. Phụ thuộc module (rút gọn)

```mermaid
flowchart BT
  provider[fineract-provider]
  core[fineract-core]
  sav[fineract-savings]
  loan[fineract-loan]
  xfer[fineract-account-transfer]
  acc[fineract-accounting]
  cob[fineract-cob]
  cmd[fineract-command*]
  sec[fineract-security]

  provider --> core & sav & loan & xfer & acc & cob & cmd & sec
  sav --> core & acc
  loan --> core & acc & charge
  xfer --> sav & loan & core
  cob --> loan & sav & core
  charge[fineract-charge] --> core
```

Đọc từ dưới lên: **provider** là chỗ duy nhất “chạy”; domain libs không tự listen port.

---

## 12. Tóm tắt vận hành cho team NPD

1. **Sửa loan** → module `fineract-loan` (+ provider nếu API/wiring).  
2. **Sửa transfer** → `fineract-account-transfer` + service impl trong provider.  
3. **Sửa log/metric theo domain** → `fineract-core` filters / `BusinessTxnLogger`.  
4. **Deploy** → luôn build **fineract-server** (cả classpath), không deploy từng module JAR riêng.  
5. **Xem log theo luồng** (một pod):  
   `grep '\[loan\]'` / `\[transfer\]` / `\[savings\]` hoặc `flow=bpm.loan` / `txn.transfer`.

---

## 13. Tham chiếu code (neo nhanh)

| Chủ đề | Nơi xem |
|--------|---------|
| Transfer cùng TX | `AccountTransfersWritePlatformServiceImpl` |
| Savings deposit/withdraw | `SavingsAccountWritePlatformServiceJpaRepositoryImpl` |
| Access log + domain tag | `RequestResponseFilter` |
| Business transfer log | `BusinessTxnLogger` |
| Module list | `settings.gradle` |
| Command roadmap | `fineract-command/README.md` |
| NPD deploy | `npd-fineract/deploy/dev-k8s/README.md` |

---

*Tài liệu mô tả logic module — cập nhật theo `npd-fineract` branch `dev-k8s`. Hình dùng Mermaid (GitHub / VS Code / Cursor preview).*
