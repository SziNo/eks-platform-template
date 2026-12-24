# EKS jogosultságok a gyakorlatban: IAM, Kubernetes RBAC és a hidak közöttük

> Ez az anyag egyetlen kérdéskört bont ki teljesen: **ki mit tehet egy EKS projektben, és hogyan adjuk meg ezt neki**. Az AWS oldal (IAM role-ok, policyk), a Kubernetes oldal (ServiceAccount, RBAC), és a kettőt összekötő EKS mechanizmusok (access entry, IRSA, OIDC, Pod Identity, node role) itt egymásra épülve szerepelnek, a **mit**, a **hogyan** (Terraform, CLI, YAML) és a **mikor** (milyen helyzetben, valós projektekben mire) kérdéseivel együtt.
>
> A végén egy **alap EKS template** jogosultsági terve van Karpenterrel és Gateway API-val, hogy lásd, mi az, ami minden EKS projektben kell, és hova kerülnek az extrák egy saját projektnél.
>
> A 18–20. fejezet a template opcionális részeit nézi jogosultsági szemmel: AWS szolgáltatások egymás között (a költségfigyelő Lambda függvények), az observability stack és a GitOps (Argo CD).
>
> A szakkifejezések angolul maradnak, ahogy a gyakorlatban is használjuk őket; az első előfordulásuknál zárójelben ott a jelentésük. A Terraform és a Helm chartok verzióit (főleg a Karpenternél és a Gateway API megvalósításoknál) mindig a használt verzió dokumentációjában ellenőrizd.

## Tartalom

1. [A nagy kép egy ábrán](#1-a-nagy-kép-egy-ábrán)
2. [A gondolkodási keret: a négy kérdés](#2-a-gondolkodási-keret-a-négy-kérdés)
3. [Alapfogalmak, amik mindenhol előjönnek](#3-alapfogalmak-amik-mindenhol-előjönnek)
4. [AWS oldal: IAM](#4-aws-oldal-iam)
5. [Kubernetes oldal: ServiceAccount és RBAC](#5-kubernetes-oldal-serviceaccount-és-rbac)
6. [A hidak EKS-en: ki hogyan jut át a másik világba](#6-a-hidak-eks-en-ki-hogyan-jut-át-a-másik-világba)
7. [Emberek és CI a clusterben: access entry, access policy, RBAC](#7-emberek-és-ci-a-clusterben-access-entry-access-policy-rbac)
8. [Node-ok: node IAM role, instance profile, node access entry](#8-node-ok-node-iam-role-instance-profile-node-access-entry)
9. [Podok az AWS felé: IRSA és Pod Identity](#9-podok-az-aws-felé-irsa-és-pod-identity)
10. [Külső rendszerek: OIDC federation (GitHub Actions és társai)](#10-külső-rendszerek-oidc-federation-github-actions-és-társai)
11. [Valós projektekben: ki mit kap](#11-valós-projektekben-ki-mit-kap)
12. [Döntések: mikor melyiket, bővítés vagy új role](#12-döntések-mikor-melyiket-bővítés-vagy-új-role)
13. [Az alap EKS template jogosultsági terve (Karpenter, Gateway API)](#13-az-alap-eks-template-jogosultsági-terve-karpenter-gateway-api)
14. [Hibakeresés](#14-hibakeresés)
15. [Ellenőrző lista és szótár](#15-ellenőrző-lista-és-szótár)
16. [Megosztott AWS account: mi közös, és hogyan különíted el a sajátodat](#16-megosztott-aws-account-mi-közös-és-hogyan-különíted-el-a-sajátodat)
17. [Az első éles futás tanulságai jogosultsági szemmel](#17-az-első-éles-futás-tanulságai-jogosultsági-szemmel)
18. [AWS szolgáltatások egymás között: service role-ok és a confused deputy](#18-aws-szolgáltatások-egymás-között-service-role-ok-és-a-confused-deputy)
19. [Observability jogosultsági szemmel](#19-observability-jogosultsági-szemmel)
20. [GitOps: delegált jogosultság](#20-gitops-delegált-jogosultság)
21. [A második éles futás tanulságai jogosultsági szemmel](#21-a-második-éles-futás-tanulságai-jogosultsági-szemmel)

---

## 1. A nagy kép egy ábrán

Egy EKS clusterben **két külön világ** van, mindkettőnek saját „beléptető rendszere”:

- **Az AWS világ:** EC2, S3, ECR, load balancerek, Route 53… Itt az **IAM** dönti el, ki mit tehet.
- **A Kubernetes világ:** podok, Deploymentek, Service-ek, Secretek… Itt a **Kubernetes RBAC** dönti el, ki mit tehet (EKS-en az access policy-kkel kiegészítve).

A két világ **nem ismeri egymás identitásait**. Egy IAM role-ról a Kubernetes semmit nem tud, egy ServiceAccountról az AWS semmit. Ezért kellenek **hidak**, és a legtöbb zavar abból jön, hogy ezeket a hidakat összekeverjük. Az egész anyag erre az ábrára épül:

```mermaid
flowchart LR
    subgraph AWS["AWS világ (IAM dönt)"]
        IAMU["IAM user / role<br/>(ember, CI)"]
        AWSAPI["AWS API<br/>(EC2, S3, ECR, ELB, Route 53)"]
    end
    subgraph K8S["Kubernetes világ (RBAC dönt)"]
        K8SAPI["Kubernetes API server"]
        SA["ServiceAccount<br/>(a pod identitása)"]
        NODE["Node (kubelet)"]
    end
    IAMU -- "access entry + access policy / RBAC<br/>(AWS identitás be a clusterbe)" --> K8SAPI
    SA -- "IRSA vagy Pod Identity<br/>(pod identitás ki az AWS-be)" --> AWSAPI
    SA -- "RBAC" --> K8SAPI
    NODE -- "node IAM role + EC2_LINUX access entry" --> K8SAPI
    NODE -- "node IAM role (instance profile)" --> AWSAPI
    IAMU -- "IAM policy" --> AWSAPI
```

Ugyanez táblázatban, ez a „térkép”, amire az anyag minden része visszautal:

| Ki (source)                         | Kihez (target) | Ki vagy? (authentication)                                            | Mit tehetsz? (authorization)    | Fejezet |
| ----------------------------------- | -------------- | -------------------------------------------------------------------- | ------------------------------- | ------- |
| **Ember vagy CI**                   | AWS API        | IAM user vagy role                                                   | IAM policy                      | 4       |
| **Ember vagy CI**                   | Kubernetes API | IAM identitás → **access entry**                                     | **access policy** vagy **RBAC** | 7       |
| **Pod**                             | Kubernetes API | **ServiceAccount token**                                             | **RBAC**                        | 5       |
| **Pod**                             | AWS API        | **IRSA** vagy **Pod Identity** (a ServiceAccounthoz kötött IAM role) | a role IAM policyjai            | 9       |
| **Node** (kubelet)                  | Kubernetes API | node IAM role → **`EC2_LINUX` access entry**                         | beépített **Node Authorizer**   | 8       |
| **Node**                            | AWS API        | node IAM role (**instance profile**)                                 | a node role IAM policyjai       | 8       |
| **Az EKS control plane**            | AWS API        | **cluster IAM role**                                                 | `AmazonEKSClusterPolicy`        | 6       |
| **Külső rendszer** (GitHub Actions) | AWS API        | **OIDC federation**                                                  | a role IAM policyjai            | 10      |

**Egy mondatban:** az **IAM** az AWS kapuja, az **RBAC** a Kubernetesé. Az **access entry** a híd, ami egy AWS-es identitást beenged a Kubernetesbe; az **IRSA** és a **Pod Identity** a fordított híd, ami egy podnak AWS-es identitást ad.

---

## 2. A gondolkodási keret: a négy kérdés

Egy projekt jogosultsági tervezése mindig két kérdésből indul: **ki kivel kommunikál**, és **ott mit tehet meg**. (Ez a _threat modeling_, vagyis fenyegetésmodellezés egyik alaplépése.) A módszer egyszerű: rajzold fel a komponenseket, és minden kapcsolatot egy nyíllal a kezdeményezőtől (_source_) a cél (_target_) felé. Minden nyílra négy kérdés:

1. **Mi a source és mi a target?** Ki kezdeményezi a kapcsolatot, és mit hív: egy **API**-t (Kubernetes API, AWS API), vagy egy másik podot / gépet?
2. **Network:** eljut-e oda a csomag? Route table, NAT gateway, security group, NetworkPolicy.
3. **Authentication** (ki vagy?): hogyan igazolja magát? IAM identitás, ServiceAccount token, access entry, tanúsítvány.
4. **Authorization** (mit tehetsz?): mit tehet pontosan, és ez a lehető legkevesebb-e (**least privilege**: csak annyi jog, amennyi a feladathoz kell)?

A **3. és 4. kérdés csak akkor merül fel, ha a target ellenőrzi**. A Kubernetes API és az AWS API mindig ellenőrzi, ki vagy és mit tehetsz; egy sima pod (pl. egy webszerver) általában nem: aki hálózatilag eléri, azt kiszolgálja. Ott a hálózati szabály az egyetlen védelem.

**A Kubernetes API-nál még egy harmadik kapu is van, az admission:** az RBAC azt dönti el, **létrehozhatsz-e** podot, az admission (pl. a Pod Security Admission) azt, hogy **ilyen** podot (pl. rootként futót) szabad-e. Ez az anyag az authenticationről és az authorizationről szól; az admission csak érintőlegesen jön elő.

**A hibaüzenet megmondja, melyik kapunál akadt el a kérés:**

| Tünet                                                         | Melyik kapu                                    | Tipikus ok                                                                                           |
| ------------------------------------------------------------- | ---------------------------------------------- | ---------------------------------------------------------------------------------------------------- |
| **Timeout** (sokáig vár, aztán elhasal)                       | Network                                        | security group, NACL, route table, NAT, NetworkPolicy; vagy egy pod nem éri el az IMDS-t (hop limit) |
| **Connection refused**                                        | Network rendben, de a porton nem hallgat semmi | rossz port, nem fut a folyamat                                                                       |
| **`401 Unauthorized`**, „You must be logged in to the server” | Authentication                                 | hiányzó access entry, rossz AWS profil, lejárt token                                                 |
| **`403 Forbidden`**, „cannot list resource … in API group …”  | Kubernetes authorization                       | kevés RBAC jog vagy rossz access policy scope                                                        |
| **`AccessDenied`**, „is not authorized to perform: …”         | AWS authorization (vagy authentication)        | hiányzó IAM policy, vagy a pod rossz role-lal (pl. a node role-lal) hív                              |

---

## 3. Alapfogalmak, amik mindenhol előjönnek

| Fogalom                          | Mit jelent                                                                                                                                          | Példa                                                                                                                                             |
| -------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Identity** (identitás)         | Akinek a nevében egy kérés érkezik                                                                                                                  | egy IAM role, egy ServiceAccount, egy Kubernetes user                                                                                             |
| **Principal**                    | Az az identitás (role, user, account vagy AWS szolgáltatás), amelyik egy AWS kérést küld, és akinek a nevében az AWS a jogosultságot ellenőrzi      | `arn:aws:iam::123456789012:role/developer`, `ec2.amazonaws.com`                                                                                   |
| **Credential**                   | A hitelesítő adat, amivel egy identitás igazolja magát                                                                                              | jelszó, access key, ideiglenes kulcs, token                                                                                                       |
| **Token**                        | Egy aláírt, általában rövid életű „igazolvány”                                                                                                      | a ServiceAccount token, egy OIDC token, az `aws eks get-token` eredménye                                                                          |
| **Authentication**               | Ki vagy? Az identitás ellenőrzése                                                                                                                   | az EKS ellenőrzi az IAM tokenedet                                                                                                                 |
| **Authorization**                | Mit tehetsz? A jog ellenőrzése                                                                                                                      | az RBAC megnézi, listázhatsz-e podokat                                                                                                            |
| **STS** (Security Token Service) | Az az AWS szolgáltatás, ami egy role felvételekor az **ideiglenes kulcsokat** kiadja                                                                | `sts:AssumeRole`, `sts:AssumeRoleWithWebIdentity`                                                                                                 |
| **OIDC** (OpenID Connect)        | Egy szabványos protokoll, amivel egy rendszer (az **issuer**, a token-kiadó) aláírt tokeneket ad ki, és egy másik rendszer ezeket ellenőrizni tudja | token-kiadók: az EKS cluster (`https://oidc.eks.<régió>.amazonaws.com/id/<ID>`), a GitHub Actions (`https://token.actions.githubusercontent.com`) |
| **Federation**                   | Amikor egy **külső** rendszer identitásaiban (tokenjeiben) megbízol, ahelyett hogy saját usert hoznál létre nekik                                   | GitHub Actions → AWS, IRSA                                                                                                                        |
| **ARN** (Amazon Resource Name)   | Egy AWS resource, identitás vagy policy egyedi azonosítója (4.2: principal, policy és resource ARN)                                                 | `arn:aws:iam::123456789012:role/my-role`                                                                                                          |
| **Least privilege**              | Mindenki csak annyi jogot kapjon, amennyi a feladatához kell                                                                                        | a LB controller csak a saját load balancereit törölheti                                                                                           |

**Principal a policyban:** trust policyban és resource-based policyban (pl. S3 bucket policy) a `Principal` mező mondja meg, **ki** kapja a jogot; egy role-ra vagy userre **csatolt** policyban nincs ilyen mező, ott az a principal, **akire a policyt csatolod**.

**Issuer és IAM OIDC provider:** az **issuer** a tokent kiadó és aláíró rendszer (egy URL, ahol a nyilvános kulcsai is elérhetők). Az AWS-ben az **IAM OIDC provider** (`aws_iam_openid_connect_provider`) az az objektum, amellyel az IAM-nek megmondod: ennek az issuernek a tokenjeit fogadd el. A role trust policyja a `sub` condition-nel szűkíti, hogy az issuer tokenjei közül pontosan melyik veheti fel a role-t (egy ServiceAccount, vagy egy repó és branch). Hasonlattal: az issuer az ország, amelyik az igazolványt kiállítja, az IAM OIDC provider a recepció listája arról, mely országok igazolványait fogadják el (9.2).

**Ideiglenes kulcs vs. állandó kulcs:** egy IAM user **access key**-e addig érvényes, amíg valaki nem törli, ezért ha kiszivárog, nagy a baj. Egy role felvételekor kapott **ideiglenes kulcs** (temporary credentials) percek vagy órák alatt lejár, és automatikusan megújul. Az egész EKS-es jogosultsági rendszer arra épül, hogy **gépeknek és programoknak soha ne kelljen állandó kulcs**: role-okat vesznek fel, és ideiglenes kulcsokkal dolgoznak.

---

## 4. AWS oldal: IAM

### 4.1 Az identitások

| Identitás                 | Mi ez                                                           | Credential                                                         | EKS-es példa                                                       |
| ------------------------- | --------------------------------------------------------------- | ------------------------------------------------------------------ | ------------------------------------------------------------------ |
| **IAM user**              | Egy tartós identitás egy embernek vagy programnak               | Állandó: jelszó, access key                                        | A saját usered egy tanuló accountban (élesben inkább SSO)          |
| **IAM group**             | Userek gyűjteménye; a groupra tett policy minden tagra érvényes | Nincs (nem tud belépni, és nem lehet egy access entry principalja) | `Developers` group a konzolos jogokhoz                             |
| **IAM role**              | **Felvehető** identitás, ideiglenes kulccsal                    | Ideiglenes, az STS-től                                             | node role, LB controller role, CI role, `developer` role           |
| **AWS service principal** | Egy AWS szolgáltatás, mint „aki” felvehet egy role-t            | –                                                                  | `eks.amazonaws.com`, `ec2.amazonaws.com`, `pods.eks.amazonaws.com` |
| **Federated principal**   | Egy külső identity provider (OIDC vagy SAML) identitásai        | A külső rendszer tokenje                                           | az EKS cluster OIDC providere (IRSA), a GitHub OIDC providere      |

**EKS-en szinte minden IAM role.** Userrel legfeljebb te jelentkezel be egy tanuló accountban; élesben az emberek is role-t vesznek fel (SSO-n át), a gépek, podok és CI rendszerek pedig kizárólag role-t.

### 4.2 Az IAM role: két policy, két kérdés

Egy role-hoz két, teljesen különböző kérdésre felelő policy tartozik:

- **Trust policy** (Terraformban `assume_role_policy`): **KI** veheti fel a role-t.
- **Permission policy** (csatolva `aws_iam_role_policy_attachment`-tel, vagy inline): **MIT** tehet, aki felvette.

**Hasonlat: a role egy maszk.** A trust policy a maszkra írt cédula: kinek szabad felvennie. A permission policyk azt mondják meg, mit tehet, aki viseli. Aki felveszi, az a session idejére **csak a maszk képességeivel** bír (a saját jogai nem adódnak hozzá), és a maszk egy idő után „lejár” (az ideiglenes kulcs érvényessége).

```mermaid
flowchart LR
    W["Aki fel akarja venni<br/>(EC2, pod, CI, ember)"] -- "1. sts:AssumeRole*" --> STS["STS"]
    STS -- "2. megnézi a TRUST policyt:<br/>felveheti-e?" --> R["IAM role"]
    STS -- "3. ideiglenes kulcs" --> W
    W -- "4. AWS hívás az ideiglenes kulccsal" --> API["AWS API"]
    API -- "5. megnézi a PERMISSION policyket:<br/>szabad-e?" --> R
```

Hogy egy role-t végül ki használ, ahhoz **két dolog** kell: a trust policy **engedje**, és valami **hivatkozzon** rá (pl. a node group `node_role_arn` mezője, egy pod identity association, egy GitHub workflow `role-to-assume` beállítása). A trust policy önmagában csak lehetőség.

```hcl
data "aws_iam_policy_document" "node_assume_role" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]   # KI: az EC2 példányok vehetik fel
    }
  }
}

resource "aws_iam_role" "node" {
  name               = "my-cluster-node"
  assume_role_policy = data.aws_iam_policy_document.node_assume_role.json   # trust policy
}

resource "aws_iam_role_policy_attachment" "node" {
  for_each = toset([
    "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy",
    "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly",
  ])
  role       = aws_iam_role.node.name
  policy_arn = each.value                                                     # permission policy: MIT
}
```

**Mi micsoda ebben a példában?** Az `aws_iam_role` sort könnyű customer managed policynak nézni, mert „mi hozzuk létre”, de az egy **role** (identitás), a „customer managed” csak policyra vonatkozik (4.3):

| Mi                      | Terraform                          | Ki hozza létre | Milyen fajta                                  |
| ----------------------- | ---------------------------------- | -------------- | --------------------------------------------- |
| A role maga             | `aws_iam_role`                     | te             | identitás (nem policy)                        |
| A trust policy          | a role `assume_role_policy` mezője | te             | a role-ba épített resource-based policy (4.3) |
| A két permission policy | `aws_iam_role_policy_attachment`   | az AWS         | AWS managed policy                            |

A trust policy azért nem customer managed, bár te írod, mert **nem önálló objektum**: nincs saját ARN-je, nem csatolható máshova, a role-lal együtt születik és törlődik. A `data "aws_iam_policy_document"` csak JSON-t állít elő HCL-ből, magában semmit nem hoz létre. A konzolon: a role **Trust relationships** füle a trust policy, a **Permissions** füle a csatolt policyk („AWS managed” felirattal).

**Miért néz ki másképp a két `data "aws_iam_policy_document"`?** Mindkettőt ugyanaz a data source gyártja (HCL-ből JSON-t), de a tartalmuk más, mert más kérdésre felelnek:

|                    | Trust policy dokumentum                                                  | Permission policy dokumentum                                            |
| ------------------ | ------------------------------------------------------------------------ | ----------------------------------------------------------------------- |
| Hova kerül a JSON  | `aws_iam_role` → `assume_role_policy`                                    | `aws_iam_policy` (customer managed) vagy `aws_iam_role_policy` (inline) |
| `principals` blokk | **van**: KI veheti fel a role-t                                          | **nincs**: a principal az, akire a policyt csatolod (3. fejezet)        |
| `actions`          | csak `sts:AssumeRole`, `sts:AssumeRoleWithWebIdentity`, `sts:TagSession` | amit a role tehet: `ecr:PutImage`, `s3:PutObject` …                     |
| `resources`        | nincs (maga a role az erőforrás)                                         | MIN: resource ARN-ek, vagy `"*"`                                        |
| `condition`        | nagyon gyakori (`:sub`, `:aud`)                                          | lehet (tag, `aws:SecureTransport` …)                                    |

_Példa a projektből (eks-platform-template, 4. fázis):_ a GitHub CI role trust dokumentumában `principals { type = "Federated" … }` és két `condition` van, a permission dokumentumban csak `actions` és `resources`:

```hcl
# Trust: KI (a GitHub egy konkrét repójának tokenje)
data "aws_iam_policy_document" "ci_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.oidc_provider_arn]
    }
    condition { ... :aud ... }
    condition { ... :sub ... }
  }
}

# Permission: MIT, MIN (principal nincs: az, akire csatolod)
data "aws_iam_policy_document" "ecr_push" {
  count = length(var.ecr_repository_arns) > 0 ? 1 : 0 # nincs repository: policy sincs (üres Resource-t az IAM elutasít)
  statement {
    actions   = ["ecr:PutImage", "ecr:UploadLayerPart", ...]
    resources = var.ecr_repository_arns
  }
}
```

**Háromféle ARN, három kérdés:** egy policyban a `Principal` (KI) végrehajthatja az `Action`-t (MIT) a `Resource`-on (MIN). A policy ARN ezek egyike sem: csak egy policy objektum címe, a MIT a policy belsejében van.

| ARN               | Mit azonosít                                           | Példa                                                     | Hol szerepel                                                                                   |
| ----------------- | ------------------------------------------------------ | --------------------------------------------------------- | ---------------------------------------------------------------------------------------------- |
| **Principal ARN** | KI: egy identitás (role, user, account)                | `arn:aws:iam::123456789012:role/my-cluster-node`          | trust policy és resource-based policy `Principal` mezője; `aws_eks_access_entry.principal_arn` |
| **Policy ARN**    | egy policy objektum címe (a tartalma mondja meg a MIT) | `arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy`       | `aws_iam_role_policy_attachment.policy_arn`                                                    |
| **Resource ARN**  | MIN: az erőforrás, amin a művelet történik             | `arn:aws:ecr:eu-west-1:123456789012:repository/service-a` | a policy `Resource` mezője                                                                     |

**A trust policy principal típusai:**

| `type`      | Kit jelent                                 | Action                                                                            | Példa                                                                                              |
| ----------- | ------------------------------------------ | --------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------- |
| `Service`   | Egy AWS szolgáltatás                       | `sts:AssumeRole` (Pod Identitynél és az újabb EKS funkcióknál + `sts:TagSession`) | `ec2.amazonaws.com` (node), `eks.amazonaws.com` (cluster), `pods.eks.amazonaws.com` (Pod Identity) |
| `AWS`       | Egy IAM user, role vagy egy egész account  | `sts:AssumeRole`                                                                  | egy admin role felvétele egy másik accountból                                                      |
| `Federated` | Egy külső OIDC / SAML provider identitásai | `sts:AssumeRoleWithWebIdentity` (OIDC)                                            | IRSA (a cluster OIDC providere), GitHub Actions                                                    |

**Az STS actionök:**

| Action                          | Ki használja                                   | Megjegyzés                                                                           |
| ------------------------------- | ---------------------------------------------- | ------------------------------------------------------------------------------------ |
| `sts:AssumeRole`                | AWS service principalok, IAM userek és role-ok | A „normál” role felvétel                                                             |
| `sts:AssumeRoleWithWebIdentity` | Egy külső OIDC identitás, egy tokennel         | IRSA és GitHub Actions; a trust policyban **mindig** `:sub` és `:aud` condition kell |
| `sts:TagSession`                | Pod Identity és más szolgáltatások             | Session tagek csatolása a felvételkor; a trust policyban engedni kell                |
| `sts:GetCallerIdentity`         | Bárki                                          | „Ki vagyok?”: `aws sts get-caller-identity`; nem kell hozzá jog                      |

### 4.3 A policyk fajtái

**Ki vagy mi kapja a policyt:**

- **Identity-based policy:** egy **identitásra** kerül (role, user, group); azt mondja meg, **mit tehet ez az identitás** („a node role olvashat bármelyik ECR repóból”).
- **Resource-based policy:** magán az **erőforráson** van; azt mondja meg, **ki férhet hozzá ehhez az erőforráshoz** („ebből a bucketből a `reporting` role olvashat”). Példák: S3 bucket policy, ECR repository policy, KMS key policy, SQS queue policy, és **a role trust policyja** is ilyen (a role mint erőforrás: ki veheti fel). Akkor kell, ha egy **másik account** éri el az erőforrást, vagy ha a hozzáférést az erőforrás oldalán is szűkíteni akarod.

**Ki kezeli a policyt (az identity-based policyk három formája):**

| Forma                       | Terraform                                    | Mikor jó                                                                                                                                                           |
| --------------------------- | -------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| **AWS managed policy**      | csak csatolod: `arn:aws:iam::aws:policy/...` | Szabványos feladatokhoz, amit az AWS karbantart: `AmazonEKSClusterPolicy`, `AmazonEKSWorkerNodePolicy`, `AmazonEBSCSIDriverPolicy`, `AmazonSSMManagedInstanceCore` |
| **Customer managed policy** | `aws_iam_policy` + attachment                | Saját, újrahasznosítható policy, több role-hoz is csatolható (pl. az LB controller hivatalos JSON-ja, vagy „olvasás a `my-app-*` bucketekből”)                     |
| **Inline policy**           | `aws_iam_role_policy`                        | Egy role-hoz szorosan tartozó, nem újrahasznosítandó, kis jog; a role-lal együtt törlődik                                                                          |

**A csatolás nem dönti el a fajtát:** minden managed policyt csatolni kell, a sajátodat is. A fajta azon múlik, **ki hozta létre és ki tartja karban** a policyt, és ez az ARN-ből látszik: `arn:aws:iam::`**`aws`**`:policy/...` az AWS-é, `arn:aws:iam::123456789012:policy/...` (a saját account ID-ddel) a tiéd.

```hcl
# 1) AWS managed: nem hozod létre, csak csatolod (ez van a 4.2 példájában)
resource "aws_iam_role_policy_attachment" "node" {
  role       = aws_iam_role.node.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy"
}

# 2) Customer managed: TE hozod létre önálló objektumként, utána csatolod (akár több role-hoz)
resource "aws_iam_policy" "read_app_buckets" {
  name   = "read-my-app-buckets"
  policy = data.aws_iam_policy_document.read_app_buckets.json
}
resource "aws_iam_role_policy_attachment" "app" {
  role       = aws_iam_role.app.name
  policy_arn = aws_iam_policy.read_app_buckets.arn   # arn:aws:iam::<account>:policy/read-my-app-buckets
}

# 3) Inline: nincs önálló policy objektum, egyetlen role része, nincs mit csatolni
resource "aws_iam_role_policy" "app_extra" {
  role   = aws_iam_role.app.id
  policy = data.aws_iam_policy_document.app_extra.json
}
```

**Ökölszabály:** van `aws_iam_policy` erőforrás → customer managed; csak egy `arn:aws:iam::aws:policy/...` ARN-t csatolsz → AWS managed; `aws_iam_role_policy` → inline.

**Vigyázat, a két Terraform név nagyon hasonlít, de mást jelent:** az `aws_iam_role_policy_attachment` egy **már létező, önálló** (AWS vagy customer managed) policyt **csatol**, és csak egy `policy_arn`-t kap; az `aws_iam_role_policy` maga **a policy tartalma** (egy `policy` JSON), ami a role-on belül él, ARN nélkül.

_Példák a projektből (eks-platform-template), melyik mikor:_

| Jog                                                                                                 | Forma                                            | Miért ez                                                      |
| --------------------------------------------------------------------------------------------------- | ------------------------------------------------ | ------------------------------------------------------------- |
| A node role alap policyjai (`AmazonEKSWorkerNodePolicy`, `AmazonEC2ContainerRegistryPullOnly`, SSM) | AWS managed, `…_attachment`                      | Szabványos feladat, az AWS karbantartja                       |
| A CI plan role `ReadOnlyAccess`-e, az apply role `AdministratorAccess`-e                            | AWS managed, `…_attachment`                      | Szabványos jogcsomagok                                        |
| A plan role joga a `*.tflock` fájlok írására                                                        | **inline** (`aws_iam_role_policy`)               | Egy role-hoz tartozik, szűk, nem újrahasznosítandó            |
| Az ecr-push role push joga a saját repókra                                                          | **inline**                                       | Ugyanaz: egyetlen role-é, a projekt repóinak ARN-jeire szabva |
| Az LB controller hivatalos policy JSON-ja (5. fázis)                                                | customer managed (`aws_iam_policy` + attachment) | Hosszú, saját objektumként kezelhető, verzióval cserélhető    |

**A határokat húzó policyk** (ezek **nem adnak** jogot, csak **felső korlátot** szabnak):

- **Permission boundary:** egy role-ra vagy userre tett „plafon”: akármit csatolsz rá, legfeljebb annyit tehet, amennyit a boundary is enged. Tipikus használat: egy fejlesztő létrehozhat role-okat a saját alkalmazásainak, de csak egy kötelező boundary-vel, így nem adhat több jogot, mint amennyit ő maga kaphat.
- **SCP** (Service Control Policy): AWS Organizations szinten, **egész accountokra** tett korlát (pl. „ebben az accountban senki nem használhat más régiót, mint az `eu-west-1`”). Egy tanuló vagy céges sandbox accountban ez gyakran ott van, és megmagyarázza az „értelmetlen” `AccessDenied`-okat.
- **Session policy:** egy role felvételekor még tovább szűkíthető az adott session joga. Ritkán kézzel; egyes szolgáltatások használják.

**Méretkorlátok, amik csak az applynál derülnek ki** (a `validate` és a `plan` nem jelzi őket):

| Korlát                                     | Érték (alapértelmezett AWS kvóta)              | Mit jelent a gyakorlatban                                      |
| ------------------------------------------ | ---------------------------------------------- | -------------------------------------------------------------- |
| Egy managed policy mérete                  | legfeljebb **6144 karakter** (szóközök nélkül) | Egy hosszú, sok conditionös policyt több policyra kell bontani |
| Csatolt managed policyk egy role-on        | **10** (kérésre 20-ig emelhető)                | A felbontásnak is van határa                                   |
| Inline policyk együttes mérete egy role-on | **10 240 karakter**                            | Hosszú jogot inkább managed policyba tegyél                    |

_Példa a projektből (eks-platform-template, 5. fázis):_ a Karpenter controller 18 statementje egyetlen policyban túllépné a 6144 karaktert, és az apply `LimitExceeded: Cannot exceed quota for PolicySize: 6144` hibával állna meg. Ezért **hat** customer managed policyra bontottuk, felelősség szerint, ugyanúgy, ahogy a hivatalos Karpenter CloudFormation sablon is teszi (`node-lifecycle`, `iam-integration`, `eks-integration`, `interruption`, `zonal-shift`, `resource-discovery`). Mellékhatásként olvashatóbb is: a konzolon egy pillantással látszik, mit tud a controller.

### 4.4 A kiértékelés: mikor engedélyezett egy kérés?

```mermaid
flowchart TD
    A["Beérkezik egy AWS kérés"] --> B{"Van explicit Deny<br/>bármelyik policyban?"}
    B -- igen --> X["ELUTASÍTVA"]
    B -- nem --> C{"SCP / permission boundary<br/>engedi? (ha van)"}
    C -- nem --> X
    C -- igen --> D{"Van Allow egy identity-based<br/>vagy resource-based policyban?"}
    D -- nem --> X2["ELUTASÍTVA (implicit deny)"]
    D -- igen --> OK["ENGEDÉLYEZVE"]
```

A három szabály, amit fejből kell tudni: alapból **minden tiltott** (implicit deny); egy **Allow** engedélyez; egy **explicit Deny mindig nyer**. (Accountok között szigorúbb: ott **mindkét** oldalnak engednie kell, a hívó identity policyjának és a cél resource policyjának is.)

### 4.5 Condition-ök és tag alapú szűkítés

A `Condition` egy policy statementet feltételhez köt. EKS-en két helyen nagyon gyakori:

**1. A trust policyban: melyik konkrét identitás veheti fel a role-t.** IRSA-nál és GitHub Actionsnél a condition nélküli `Federated` trust policy azt jelentené, hogy **bárki**, akinek az adott providertől tokenje van (a cluster **bármelyik** ServiceAccountja, vagy a GitHub **bármelyik** repója!) felveheti a role-t. Ezért ott a `:sub` (subject: pontosan kinek szól a token) és az `:aud` (audience: kinek szól, az STS-nek) condition kötelező gyakorlat.

**2. A permission policyban: tag alapú szűkítés.** Ha egy controller futás közben hoz létre erőforrásokat (load balancereket, EC2 példányokat, EBS volume-okat), a nevüket előre nem tudni, ezért a policyban `"Resource": "*"` áll, és a szűkítés **tagekkel** történik: csak azt törölheti, amit ő hozott létre és megjelölt.

```json
{
  "Effect": "Allow",
  "Action": ["elasticloadbalancing:DeleteLoadBalancer"],
  "Resource": "*",
  "Condition": { "Null": { "aws:ResourceTag/elbv2.k8s.aws/cluster": "false" } }
}
```

A `Null … "false"` jelentése: a tag **nem hiányzik**, vagyis csak az LB controller által létrehozott (megjelölt) load balancert törölheti. Szigorúbb, ha a tag **értékét** is a cluster nevéhez kötöd (`StringEquals` … `[var.cluster_name]`), így egy másik cluster controllerének erőforrásaihoz sem nyúlhat ugyanabban az accountban.

**Még egy gyakori eset: condition egy resource-based policy explicit Deny-jában.** _Példa a projektből (a Terraform state bucket policyja, 0. fázis):_ minden olyan kérést tilt, ami nem HTTPS-en jön. Mivel explicit Deny, még egy admint is megállít (4.4).

```hcl
statement {
  effect  = "Deny"
  actions = ["s3:*"]
  principals {
    type        = "*"
    identifiers = ["*"]              # Deny-nál a "mindenki" pont az, amit akarunk
  }
  resources = [
    aws_s3_bucket.tfstate.arn,         # maga a bucket (pl. ListBucket)
    "${aws_s3_bucket.tfstate.arn}/*",  # a benne lévő objektumok (pl. GetObject a state fájlra)
  ]
  condition {
    test     = "Bool"
    variable = "aws:SecureTransport"
    values   = ["false"]
  }
}
```

Két tanulság: (1) a bucket és az objektumai **két külön resource ARN** (4.2): a `/*` nélkül a state fájl olvasása HTTP-n át **nem** lenne tiltva; (2) egy Deny-only policy `"*"` principallal sem tesz publikussá semmit, ezért nem ütközik a public access block `block_public_policy` beállításával.

**A tag alapú szűkítés kulcsai és operátorai,** ahogy a hivatalos LB controller és Karpenter policykban előjönnek:

| Kulcs / operátor                            | Mit jelent                                                                              |
| ------------------------------------------- | --------------------------------------------------------------------------------------- |
| `aws:RequestTag/<kulcs>`                    | a tag, amit a **kérés** rá akar tenni egy **új** erőforrásra (létrehozáskor)            |
| `aws:ResourceTag/<kulcs>`                   | a tag, ami **már rajta van** egy meglévő erőforráson (módosításkor, törléskor)          |
| `Null` + `"false"` / `"true"`               | a tag **jelen van** / **hiányzik**                                                      |
| `StringEquals` / `StringLike`               | pontos egyezés / minta `*`-gal (pl. „a nodepool tag létezik”: `StringLike … "*"`)       |
| `StringEqualsIfExists`                      | csak akkor ellenőriz, ha a kulcs egyáltalán szerepel a kérésben                         |
| `ForAllValues:StringEquals` + `aws:TagKeys` | a kérésben szereplő **minden** tag kulcsnak a listában kell lennie                      |
| `aws:RequestedRegion`                       | régióra szűkít; ott jó, ahol az action nem szűkíthető erőforrásra (pl. `ec2:Describe*`) |

A minta mindkét controllernél ugyanaz: **létrehozni csak megjelölve lehet** (`aws:RequestTag`), **módosítani és törölni csak azt, ami már meg van jelölve** (`aws:ResourceTag`), és a `aws:TagKeys` megakadályozza, hogy egy idegen erőforrásra utólag ráírja a saját tagjét, és azt „sajátjaként” törölje.

**A saját tagjeid (pl. `Project`, `Owner`) nem jutnak el maguktól a controllerek erőforrásaira.** A Terraform AWS providerének `default_tags`-e csak arra kerül rá, amit **maga a Terraform** hoz létre. Amit egy controller hoz létre futás közben, a saját API-hívásaival, arról a Terraform nem tud, ezért a tageket a controllernek kell átadni. _Példa a projektből (az első éles futás előtt és után):_

| Ki hozza létre                          | Mit                                           | Honnan kapja a tageket                                                                                                          |
| --------------------------------------- | --------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------- |
| Terraform                               | VPC, EKS, IAM, S3, NAT …                      | a provider `default_tags`-e                                                                                                     |
| LB controller                           | NLB, listener, target group, security groupok | a Helm `defaultTags` értéke                                                                                                     |
| Karpenter                               | EC2 példányok és a köteteik                   | az `EC2NodeClass` `spec.tags` mezője                                                                                            |
| EBS CSI driver                          | a PVC-k kötetei                               | az addon konfigurációja: `controller.extraVolumeTags`                                                                           |
| Managed node group (EKS + Auto Scaling) | a system node-ok és a köteteik                | a launch template `tag_specifications` blokkjai (`instance`, `volume`); a `default_tags` csak magára a launch template-re kerül |

A controllerek **saját** tagjei (pl. `elbv2.k8s.aws/cluster`, `karpenter.sh/nodepool`) ettől függetlenül rákerülnek: azokra a policyk szűkítése épül (lásd fent). A te tagjeid a **megtaláláshoz** és a **számlához** kellenek (16. fejezet), nem a jogosultsághoz.

### 4.6 `iam:PassRole`: amikor valaki egy role-t ad tovább

Egy fogalom, ami EKS-en (főleg Karpenternél) előjön, és elsőre zavaró: ha egy identitás egy **másik role-t rendel hozzá egy erőforráshoz** (pl. egy EC2 példányt indít egy instance profile-lal, vagy egy EKS node groupot hoz létre egy node role-lal), ahhoz neki **`iam:PassRole`** jog kell **arra a role-ra**.

**Miért:** különben bárki, aki EC2-t indíthat, elindíthatna egy gépet egy admin role-lal, és azon keresztül admin lenne. A `PassRole` azt szabályozza, **melyik role-okat adhatod tovább**. Példa: a Karpenter controller policyjában van egy `iam:PassRole` a **Karpenter node role**-ra (és csak arra), mert a Karpenter az általa indított EC2 példányoknak ezt a role-t adja.

**A hívó és a használó identitás nem ugyanaz.** A `PassRole` (és pl. az `eks:CreatePodIdentityAssociation`) annak kell, **aki az API-t hívja** és a role-t hozzárendeli (pl. a Terraform a te nevedben, egy CI role, egy controller), **nem** annak, aki utána a role-t használja (a pod, az EC2 példány). Ezért nem látod ezeket a jogokat egy pod role policyjában: a Terraform kód **használja** őket, nem **adja**. Kódba akkor kerülnek, ha egy szűkebb identitásnak kell megengedni a továbbadást.

_Példa: egy fejlesztői role, ami a saját appjainak Pod Identity role-t rendelhet, de csak a saját role-jait, és csak Pod Identitynek (9.3):_

```hcl
statement {
  actions   = ["eks:CreatePodIdentityAssociation", "eks:DeletePodIdentityAssociation"]
  resources = ["*"]                                        # vagy a cluster ARN-jére szűkítve
}
statement {
  actions   = ["iam:PassRole"]
  resources = ["arn:aws:iam::<account>:role/team-a-*"]     # CSAK a csapat saját role-jai
  condition {
    test     = "StringEquals"
    variable = "iam:PassedToService"                       # és csak a Pod Identity szolgáltatásnak
    values   = ["pods.eks.amazonaws.com"]
  }
}
```

PassRole nélkül ugyanez a fejlesztő a `vpc-cni` role-t, vagy egy admin role-t is a saját podjához rendelhetné.

---

## 5. Kubernetes oldal: ServiceAccount és RBAC

### 5.1 Kik az identitások a Kubernetesben?

A Kubernetesben kétféle identitás van, és nagyon máshogy működnek:

|                                 | **User és group** (emberek, CI)                                                                                                                         | **ServiceAccount** (programok a podokban)                                                                                                                                         |
| ------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Van róla objektum a clusterben? | **Nincs.** Nincs „User” típusú objektum; a felhasználó nevét és groupjait egy **authenticator** mondja meg a bejelentkezéskor (EKS-en: az access entry) | **Van:** `kind: ServiceAccount`, egy namespace-ben                                                                                                                                |
| Honnan jön                      | EKS-en az IAM identitásodból, az access entryn át (7. fejezet)                                                                                          | A pod `spec.serviceAccountName` mezőjéből; ha nincs megadva, a namespace `default` ServiceAccountja                                                                               |
| Credential                      | Az `aws eks get-token` által készített token                                                                                                            | Egy **projected ServiceAccount token** (rövid életű, automatikusan megújuló, aláírt token), amit a kubelet a podba mountol: `/var/run/secrets/kubernetes.io/serviceaccount/token` |
| Kubernetes neve                 | amit az access entry ad (pl. az IAM ARN-ből képzett név)                                                                                                | `system:serviceaccount:<namespace>:<név>`                                                                                                                                         |

**Hétköznapi nyelven:** a ServiceAccount egy **belépőkártya egy programnak**. Ha egy podban futó programnak beszélnie kell a Kubernetesszel (pl. listáznia kell a podokat), ezzel igazolja, kicsoda. Önmagában semmilyen jogot nem ad; a jogokat az RBAC köti hozzá. EKS-en pedig ugyanez a ServiceAccount a „horgony”, amihez egy **IAM role-t** lehet kötni (9. fejezet), így ugyanaz a kártya az AWS ajtóit is nyithatja.

### 5.2 RBAC: Role, ClusterRole, RoleBinding, ClusterRoleBinding

Az **RBAC** (Role-Based Access Control, szerepkör alapú hozzáférés-szabályozás) a Kubernetes saját authorization rendszere. Négy objektumból áll, két kérdésre:

|                        | Egy namespace-ben | Az egész clusterben  |
| ---------------------- | ----------------- | -------------------- |
| **MIT lehet csinálni** | `Role`            | `ClusterRole`        |
| **KINEK adjuk**        | `RoleBinding`     | `ClusterRoleBinding` |

Egy szabály (`rule`) három részből áll: **`apiGroups`** (melyik API csoport: `""` a core, pl. pods, services; `apps` a deployments; `gateway.networking.k8s.io` a Gateway API), **`resources`** (milyen objektumok), **`verbs`** (mit: `get`, `list`, `watch`, `create`, `update`, `patch`, `delete`).

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: pod-reader
  namespace: demo
rules:
- apiGroups: [""]
  resources: ["pods", "pods/log"]
  verbs: ["get", "list", "watch"]          # MIT: podok és logjaik olvasása
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: pod-reader-binding
  namespace: demo
subjects:                                   # KINEK
- kind: ServiceAccount                      # egy program (pod)
  name: my-app
  namespace: demo
- kind: Group                               # emberek (az access entry kubernetes_groups-ából, 7. fejezet)
  name: demo-readers
  apiGroup: rbac.authorization.k8s.io
roleRef:
  kind: Role
  name: pod-reader
  apiGroup: rbac.authorization.k8s.io
```

**Négy dolog, amit az RBAC-ról tudni kell:**

1. **Csak engedélyez, tiltani nem tud.** Nincs „Deny” szabály; amit semmi nem enged, az tiltott. A jogok összeadódnak: ha valaki két Bindingből két Role-t kap, mindkettő jogait megkapja.
2. **ClusterRole + RoleBinding = egy közös szabálygyűjtemény, namespace-re szűkítve.** Egy ClusterRole-t egy **RoleBinding**-gel is lehet adni: ilyenkor a jogok **csak abban a namespace-ben** érvényesek. Így nem kell minden namespace-ben ugyanazt a Role-t újra megírni. A beépített `admin`, `edit`, `view` ClusterRole-okat pont így szokás használni („a `demo` namespace-ben `edit`”).
3. **A beépített ClusterRole-ok:** `cluster-admin` (mindent mindenhol), `admin` (mindent egy namespace-ben, a jogok kiosztását is), `edit` (objektumokat módosíthat, jogokat nem), `view` (csak olvasás, Secretek nélkül). Ezek a kiindulópontok; az EKS access policyk is ezekre képeződnek le (7. fejezet).
4. **Nem lehet több jogot adni, mint amennyi neked van** (privilege escalation védelem): egy RoleBindinget csak az hozhat létre, akinek magának is megvannak a benne szereplő jogok (vagy kifejezetten `bind` / `escalate` joga van). Ezért egy `edit` jogú fejlesztő nem tudja magát adminná tenni.

### 5.3 Mikor kell RBAC, és mikor nem?

- **Kell**, ha egy **pod a Kubernetes API-t hívja**: controllerek (LB controller, Karpenter, ExternalDNS, cert-manager), monitoring (Prometheus listázza a podokat), deploy eszközök (ArgoCD), operátorok. **Erre nincs AWS-es kiváltás**: egy pod Kubernetes jogait mindig ServiceAccount + RBAC adja.
- **Kell**, ha egy **embernek finomabb jog** kell, mint amit az EKS access policyk tudnak (7. fejezet).
- **Nem kell**, ha az alkalmazás **nem hívja a Kubernetes API-t** (egy webszerver, egy API, egy reverse proxy). Ez a legtöbb saját alkalmazás. Ilyenkor a pod a `default` ServiceAccounttal, jogok nélkül fut, és érdemes a tokent sem beletenni: `automountServiceAccountToken: false`. (Ha viszont IRSA-t vagy Pod Identityt használ az AWS-hez, akkor **saját** ServiceAccount kell neki, de RBAC jog továbbra sem.)

**A Helm chartok és az addonok** a saját ServiceAccountjukat, ClusterRole-jukat és Bindingjüket általában **maguk létrehozzák**. Neked ilyenkor csak az AWS oldal (az IAM role) a dolgod. Saját alkalmazásnál, ami a Kubernetes API-t hívja, neked kell megírni.

```bash
# Mit tehet egy ServiceAccount? (a --as-szel "megszemélyesíted")
kubectl auth can-i list pods -n demo --as=system:serviceaccount:demo:my-app
kubectl auth can-i --list -n demo --as=system:serviceaccount:demo:my-app
# Ki vagyok most a Kubernetes szemében? (a saját bejelentkezésed)
kubectl auth whoami
```

---

## 6. A hidak EKS-en: ki hogyan jut át a másik világba

Most, hogy mindkét oldalt láttuk, jöhetnek a hidak. Négy van, és mindegyik **más irányba** visz:

```mermaid
flowchart TB
    subgraph AWS["AWS (IAM)"]
        CR["cluster IAM role"]
        NR["node IAM role"]
        HR["ember / CI IAM role"]
        PR["alkalmazás IAM role"]
    end
    subgraph K8S["Kubernetes"]
        CP["EKS control plane"]
        KUBELET["kubelet a node-on"]
        USER["Kubernetes user / group"]
        SAx["ServiceAccount"]
    end
    CP -- "1. a control plane AWS-t hív" --> CR
    KUBELET -- "2. a node: instance profile + EC2_LINUX access entry" --> NR
    HR -- "3. access entry: AWS identitás → Kubernetes identitás" --> USER
    SAx -- "4. IRSA / Pod Identity: ServiceAccount → IAM role" --> PR
```

| #   | Híd                                                                     | Irány                         | Mire jó                                                                                                     | Fejezet |
| --- | ----------------------------------------------------------------------- | ----------------------------- | ----------------------------------------------------------------------------------------------------------- | ------- |
| 1   | **Cluster IAM role**                                                    | EKS control plane → AWS       | Az EKS (az AWS által üzemeltetett control plane) kezelhessen dolgokat a VPC-dben (pl. hálózati interfészek) | lent    |
| 2   | **Node IAM role** + **instance profile** + **`EC2_LINUX` access entry** | node → AWS, node → Kubernetes | A node csatlakozzon a clusterhez, húzzon image-et, kezelje a pod IP-ket                                     | 8       |
| 3   | **Access entry** (+ access policy vagy RBAC)                            | AWS identitás → Kubernetes    | Emberek és CI beléphessenek a clusterbe                                                                     | 7       |
| 4   | **IRSA** vagy **Pod Identity**                                          | ServiceAccount → AWS          | Egy pod a saját, szűk IAM role-jával hívhassa az AWS-t                                                      | 9       |

### 6.1 A cluster IAM role

Az EKS control plane-t az AWS üzemelteti, de a **te VPC-dben** is dolgozik: pl. hálózati interfészeket (ENI) hoz létre a subnetjeidben, hogy a control plane elérje a node-okat. Ehhez kell egy role, amit az **EKS** vesz fel (`eks.amazonaws.com`), az `AmazonEKSClusterPolicy`-vel. **Egyszer** hozod létre, a cluster létrehozásakor; utána nincs vele teendő.

```hcl
data "aws_iam_policy_document" "cluster_assume_role" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "cluster" {
  name               = "my-cluster-cluster"
  assume_role_policy = data.aws_iam_policy_document.cluster_assume_role.json
}

resource "aws_iam_role_policy_attachment" "cluster" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

resource "aws_eks_cluster" "this" {
  name     = "my-cluster"
  role_arn = aws_iam_role.cluster.arn
  # ...
}
```

(Az `sts:TagSession` a trust policyban az újabb EKS funkciókhoz kell, pl. az Auto Mode-hoz; egy sima clusternél sem árt.)

Ezen kívül az AWS magától létrehoz **service-linked role**-okat (pl. `AWSServiceRoleForAmazonEKS`, az Elastic Load Balancingé), amelyek egy-egy AWS szolgáltatás saját működéséhez kellenek. Ezeket **nem te kezeled**; csak tudd, hogy ha a konzolon látod őket, nem kell törölni.

### 6.2 A credential lánc: honnan veszi a kulcsot egy program?

Ez a háttér-tudás megmagyarázza a legtöbb „miért ezzel a role-lal hív?” rejtélyt. Az AWS SDK-k és a CLI egy **rögzített sorrendben** keresik a credentialt, és **az elsőt** használják, amit találnak (egyszerűsítve):

1. **Környezeti változók** (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`): ha valaki beleírta a podba (ne tedd).
2. **Web identity token** (`AWS_ROLE_ARN` + `AWS_WEB_IDENTITY_TOKEN_FILE`): ez az **IRSA**.
3. **Container credentials** (`AWS_CONTAINER_CREDENTIALS_FULL_URI`): ez a **Pod Identity** (és az ECS).
4. **Instance metadata (IMDS)**: a **node IAM role**, az instance profile-on át.

(A valódi lánc hosszabb: a gépeden pl. a `~/.aws/credentials` és `~/.aws/config` profiljai, az SSO is rajta vannak, a 2. és 3. pont előtt. Egy podban ezek a fájlok jellemzően nincsenek, ezért ott a fenti négy számít.)

**Ebből következik:** ha egy podnál elrontod az IRSA-t vagy a Pod Identityt (pl. elírod a ServiceAccount nevét), az SDK **továbbmegy a listán**, és ha eléri az IMDS-t, **csendben a node role-lal** fog hívni. Ez vagy `AccessDenied`-et ad (jobbik eset), vagy működik, de rossz, túl széles jogokkal. Ezért szokás a node-on a **hop limitet 1-re** állítani (8.4): így a normál podok nem érik el az IMDS-t, és egy elrontott beállítás azonnal kiderül, ahelyett hogy csendben a node jogaival futna.

---

## 7. Emberek és CI a clusterben: access entry, access policy, RBAC

### 7.1 Hogyan jutsz be egyáltalán?

Amikor `kubectl get pods`-ot futtatsz egy EKS clusteren, ez történik:

```mermaid
sequenceDiagram
    participant K as kubectl (a gépeden)
    participant CLI as aws eks get-token
    participant API as EKS API server
    participant AE as Access entries
    participant AZ as Authorization (access policy / RBAC)
    K->>CLI: a kubeconfig exec bejegyzése meghívja
    CLI-->>K: token az aktuális IAM identitásodból (aws profil)
    K->>API: kérés + token
    API->>AE: ki ez az IAM identitás? van rá access entry?
    AE-->>API: igen: Kubernetes user + groupok (+ access policyk)
    API->>AZ: szabad-e neki "list pods" a namespace-ben?
    AZ-->>API: igen / nem
    API-->>K: podok listája, vagy 401 / 403
```

- **A token:** az `aws eks update-kubeconfig` beír a `~/.kube/config`-ba egy **exec** bejegyzést, ami minden kérésnél lefuttatja az `aws eks get-token`-t. Ez a **jelenlegi AWS identitásodból** (a profilodból, SSO-ból, a CI role-ból) készít egy rövid életű tokent. A Kubernetes tehát mindig azt látja, **ki vagy éppen az AWS-ben**.
- **Az access entry** (`aws_eks_access_entry`): **ki léphet be**, vagyis egy vendéglista. Egy IAM principal (user vagy role) felvétele a clusterbe. Ha nincs rajta a listán: `401 Unauthorized` („You must be logged in to the server”).
- **Az authorization:** mit tehet bent. Két módon adható, és a kettő kombinálható:
  - **Access policy** (`aws_eks_access_policy_association`): az AWS kész jogcsomagjai, RBAC írása nélkül;
  - **RBAC:** az access entry **`kubernetes_groups`**-ot kap, és a clusterben egy RoleBinding ad jogot ennek a groupnak.

**Fontos:** egy IAM policy (pl. `AdministratorAccess`) **nem ad jogot a clusterben**. Lehetsz teljes AWS admin, ha nincs access entryd, a `kubectl` `401`-et ad. A két világ jogai függetlenek; az access entry a híd.

**A Terraform `helm` és `kubernetes` providere ugyanígy lép be,** mint a `kubectl`: nem egy elmentett tokennel, hanem minden kérésnél egy friss tokennel, a **futtató** aktuális AWS identitásából. Ezért kell access entry annak is, aki (vagy ami, pl. a CI apply role) a platform rootot futtatja. _Példa a projektből:_

```hcl
data "aws_eks_cluster" "this" {
  name = var.cluster_name                     # a clusternek már léteznie kell (ezért külön root a platform)
}

provider "kubernetes" {
  host                   = data.aws_eks_cluster.this.endpoint
  cluster_ca_certificate = base64decode(data.aws_eks_cluster.this.certificate_authority[0].data)
  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = ["eks", "get-token", "--cluster-name", var.cluster_name, "--region", var.region]
  }
}
```

A token kb. 15 percig érvényes; az `exec` minden híváskor újat kér. A helm provider 3.x-ben ugyanezt egy `kubernetes = { … }` **objektumként** kapja (nem blokként).

_A projektben (6. fázis óta):_ a platform rootot **csak helyben** futtatod, a CI nem. Az EKS API publikus végpontja csak a te IP-det engedi (`public_access_cidrs`), így egy GitHub runner el sem érné; ezért a CI apply role-ja nem kap access entryt (least privilege, 10.2).

### 7.2 Access policyk: az AWS kész jogcsomagjai

| Access policy                 | Mit tehet                                                       | Kubernetes megfelelője |
| ----------------------------- | --------------------------------------------------------------- | ---------------------- |
| `AmazonEKSClusterAdminPolicy` | Mindent, az egész clusterben                                    | `cluster-admin`        |
| `AmazonEKSAdminPolicy`        | Szinte mindent (a jogok kiosztását is); namespace-re szűkíthető | `admin`                |
| `AmazonEKSEditPolicy`         | Objektumokat módosíthat, jogokat (RBAC) nem adhat               | `edit`                 |
| `AmazonEKSViewPolicy`         | Csak olvasás (Secretek nélkül)                                  | `view`                 |

(Van még néhány speciális access policy, pl. az Auto Mode node-jaihoz; a teljes listát az `aws eks list-access-policies` adja.)

Az **`access_scope`** dönti el, hol érvényes: `cluster` (mindenhol), vagy `namespace` (csak a megadott namespace-ekben).

```hcl
# Egy fejlesztői role: csak a saját namespace-ében szerkeszthet
resource "aws_eks_access_entry" "developers" {
  cluster_name  = aws_eks_cluster.this.name
  principal_arn = "arn:aws:iam::123456789012:role/developers"
  type          = "STANDARD"
}

resource "aws_eks_access_policy_association" "developers_edit" {
  cluster_name  = aws_eks_cluster.this.name
  principal_arn = aws_eks_access_entry.developers.principal_arn
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSEditPolicy"
  access_scope {
    type       = "namespace"
    namespaces = ["team-a"]                    # máshol: 403 Forbidden
  }
}
```

### 7.3 Ha finomabb jog kell: `kubernetes_groups` + RBAC

Az access policyk négy „méretben” jönnek (admin, edit, view). Ha valakinek **pontosan** kell valami (pl. „podokat és logokat olvashat, és újraindíthatja a Deploymenteket, de mást nem”), akkor az access entry egy **Kubernetes groupot** kap, és a jogot egy saját Role adja:

```hcl
resource "aws_eks_access_entry" "oncall" {
  cluster_name      = aws_eks_cluster.this.name
  principal_arn     = "arn:aws:iam::123456789012:role/oncall"
  type              = "STANDARD"
  kubernetes_groups = ["oncall"]               # a jogot a clusterben egy Binding adja ennek a groupnak
}
# Nincs aws_eks_access_policy_association.
```

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: oncall
rules:
- apiGroups: [""]
  resources: ["pods", "pods/log", "events"]
  verbs: ["get", "list", "watch"]
- apiGroups: ["apps"]
  resources: ["deployments"]
  verbs: ["get", "list", "patch"]              # a "rollout restart" egy patch
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: oncall
subjects:
- kind: Group
  name: oncall                                 # az access entry kubernetes_groups értéke
  apiGroup: rbac.authorization.k8s.io
roleRef:
  kind: ClusterRole
  name: oncall
  apiGroup: rbac.authorization.k8s.io
```

A teljes lánc egy embernél:

```
IAM role (oncall) → access entry (kubernetes_groups = ["oncall"]) → ClusterRoleBinding (Group: oncall) → ClusterRole (oncall)
```

### 7.4 Mikor melyiket?

| Helyzet                                                                               | Megoldás                                                                                              | Miért                                                                  |
| ------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------- |
| Platform adminok (a cluster üzemeltetői)                                              | access entry + `AmazonEKSClusterAdminPolicy`, `cluster` scope                                         | Mindenhez hozzá kell férniük; RBAC írása felesleges                    |
| A Terraform / CI pipeline, ami Helm chartokat és Kubernetes objektumokat telepít      | access entry + `AmazonEKSClusterAdminPolicy` (vagy szűkebb, ha csak bizonyos namespace-ekbe deployol) | A chartok ClusterRole-okat és CRD-ket is létrehoznak, ehhez admin kell |
| Egy csapat fejlesztői, a saját namespace-ükben                                        | access entry + `AmazonEKSEditPolicy`, `namespace` scope                                               | Egy sorral megoldható, RBAC nélkül                                     |
| Auditorok, támogatók, akiknek csak nézniük kell                                       | access entry + `AmazonEKSViewPolicy`                                                                  | Csak olvasás                                                           |
| On-call, aki olvas és újraindít, de nem módosít                                       | `kubernetes_groups` + saját ClusterRole                                                               | Ilyen „méret” nincs az access policyk között                           |
| Fejlesztők, akik **HTTPRoute**-ot hozhatnak létre, de **Gateway**-t nem (Gateway API) | `kubernetes_groups` + saját Role (13.6)                                                               | A Gateway API szerepkörei finom RBAC-ot igényelnek                     |

**Ökölszabály:** amíg egy access policy pontosan elég, azt használd (kevesebb kód, az AWS-ben egy helyen látszik, a CloudTrail naplózza). RBAC-ot akkor írj, ha a négy méret egyike sem illik.

### 7.5 Az `authentication_mode` és a régi `aws-auth`

Az `aws_eks_cluster` `access_config` blokkjában:

| `authentication_mode` | Jelentés                                          |
| --------------------- | ------------------------------------------------- |
| `API`                 | **Csak access entry** (új clusternél ezt válaszd) |
| `API_AND_CONFIG_MAP`  | Mindkettő, átmenetileg (migrációhoz)              |
| `CONFIG_MAP`          | Csak a régi `aws-auth` ConfigMap                  |

A régi módszer egy ConfigMap volt a `kube-system` namespace-ben (`aws-auth`), ami IAM identitásokat Kubernetes userekhez és groupokhoz kötött (`mapRoles`, `mapUsers`; az admin a `system:masters` groupot kapta). Azért váltották le, mert a clusteren belül, `kubectl`-lel szerkesztett YAML volt: egy elírás **mindenkit kizárhatott**, köztük a node-okat is, és nem látszott az AWS-ben. Az access entry AWS API objektum: Terraformmal kezelhető, és a CloudTrail naplózza. Régi leírásokban és interjúkon még gyakran előjön, ezért jó felismerni.

```hcl
resource "aws_eks_cluster" "this" {
  # ...
  access_config {
    authentication_mode                         = "API"
    bootstrap_cluster_creator_admin_permissions = false   # ne legyen "rejtett" admin, lásd lent
  }
}
```

### 7.6 Az admin lista: két csapda

**1. `bootstrap_cluster_creator_admin_permissions = true`:** az EKS automatikusan admin access entryt ad **annak, aki létrehozta a clustert**, de ez **nincs a Terraform state-ben**. Ha ugyanannak a principalnak Terraformmal is létrehozol egy entryt, ütközik; ha a létrehozó egy CI role volt, az adminod „láthatatlanul” egy pipeline lesz. Explicit kezelésnél: `false`, és az adminok egy listából jönnek.

**2. Az admin a `data "aws_caller_identity"`-ből:** ilyenkor mindig az lesz az admin, **aki éppen futtatja az `apply`-t**. Ha egyszer CI-ból fut, a CI role lesz az admin, és a saját usered kizárja magát. Ezért egy **fix lista** a tfvars-ban:

```hcl
variable "cluster_admin_principal_arns" {
  description = "IAM principalok, akik cluster admin jogot kapnak (pl. a saját role-od és a CI role)"
  type        = set(string)
}

resource "aws_eks_access_entry" "admin" {
  for_each      = var.cluster_admin_principal_arns
  cluster_name  = aws_eks_cluster.this.name
  principal_arn = each.value
  type          = "STANDARD"
}

resource "aws_eks_access_policy_association" "admin" {
  for_each      = var.cluster_admin_principal_arns
  cluster_name  = aws_eks_cluster.this.name
  principal_arn = aws_eks_access_entry.admin[each.key].principal_arn
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
  access_scope { type = "cluster" }
}
```

**SSO-s role-oknál** egy apróság: az AWS SSO (IAM Identity Center) által létrehozott role-ok ARN-jében van egy `aws-reserved/sso.amazonaws.com/…` útvonal; az access entryhez a role ARN-t **útvonal nélkül** kell megadni (`arn:aws:iam::<account>:role/AWSReservedSSO_…`). Az `aws sts get-caller-identity` kimenetéből (`assumed-role/...`) a role neve kiolvasható.

_Példa a projektből: a csapda validációval megfogva._ Az admin lista változója ellenőrzi az ARN formáját, és elutasítja az SSO útvonalat, így a hiba már a `terraform validate`-nél kiderül, nem apply közben:

```hcl
validation {
  condition = alltrue([
    for arn in var.cluster_admin_principal_arns :
    can(regex("^arn:aws:iam::[0-9]{12}:(user|role)/", arn)) && !strcontains(arn, "aws-reserved/")
  ])
  error_message = "IAM user or role ARN; for SSO roles remove the 'aws-reserved/sso.amazonaws.com/...' path."
}
```

**Ha a CI role-t is Terraformból teszed az admin listára** (_a projektben a 4. fázisban így volt, a 6. fázisban kivettük, lásd 10.2; a minta ettől még hasznos_): a CI role ARN-je az első applyig `known after apply`, a `for_each` **kulcsa** viszont nem lehet ismeretlen (hibát ad: _"The for_each value depends on resource attributes that cannot be determined until apply"_). Az **érték** lehet ismeretlen, ezért a set-et egy fix kulcsú mappé alakítjuk:

```hcl
locals {
  cluster_admins = merge(
    { for arn in var.cluster_admin_principal_arns : arn => arn },   # emberek: kulcs = az ARN (ismert)
    { gha-apply = module.github_oidc.role_arns["apply"] },          # CI: fix kulcs, az ARN (érték) még ismeretlen
  )
}
resource "aws_eks_access_entry" "admin" {
  for_each      = local.cluster_admins
  principal_arn = each.value
  # ...
}
```

**Ellenőrzés CLI-vel:**

```bash
aws eks list-access-entries --cluster-name my-cluster
aws eks list-associated-access-policies --cluster-name my-cluster --principal-arn <arn>
kubectl auth whoami                                     # milyen userként és groupokkal lát a cluster
kubectl auth can-i create deployments -n team-a         # yes / no
```

---

## 8. Node-ok: node IAM role, instance profile, node access entry

### 8.1 Mit csinál egy node, amihez jog kell?

Egy worker node (egy EC2 példány) két irányba is beszél:

- **A Kubernetes API felé (a kubelet):** jelenti a node állapotát, lekéri a rá ütemezett podokat, frissíti a podjai státuszát.
- **Az AWS API felé:** **image-et húz az ECR-ből** (ezt a kubelet és a container runtime csinálja, **nem a pod**), a VPC CNI pedig hálózati interfészeket és IP címeket kér a podoknak (ha nincs saját role-ja, 9.6).

Mindkettő a **node IAM role**-lal megy.

### 8.2 A node IAM role, az instance profile és az IMDS

```mermaid
flowchart LR
    R["node IAM role<br/>(trust: ec2.amazonaws.com)"] --> IP["instance profile<br/>(a role 'tartója')"]
    IP --> EC2["EC2 példány (node)"]
    EC2 -- "a programok innen kérik<br/>az ideiglenes kulcsot" --> IMDS["IMDS<br/>169.254.169.254"]
```

- **A node IAM role** policyjai: `AmazonEKSWorkerNodePolicy` (a node csatlakozása, és a Pod Identity agent jogai), `AmazonEC2ContainerRegistryReadOnly` (image letöltés az ECR-ből; újabban van egy szűkebb `AmazonEC2ContainerRegistryPullOnly` is), és **ha a VPC CNI nem kap saját role-t**, az `AmazonEKS_CNI_Policy`. Hasznos extra: `AmazonSSMManagedInstanceCore`, hogy SSM Session Managerrel be lehessen lépni a node-ra SSH nélkül.
- **Az instance profile** a „tartó”, amin keresztül egy EC2 példány megkap egy role-t. **Managed node groupnál az EKS létrehozza**, Karpenternél a Karpenter (a node role neve alapján); `aws_iam_instance_profile` csak sima EC2-nél vagy self-managed node-oknál kell.
- **Az IMDS** (Instance Metadata Service, `169.254.169.254`): a példányon futó programok innen kérik a role ideiglenes kulcsát.

### 8.3 A node access entry: a node „automatikus” Kubernetes identitása

A kubeletnek is be kell jutnia a Kubernetes API-ba, ezért neki is kell egy **access entry**, de egy speciális típus: **`EC2_LINUX`** (Windows node-oknál `EC2_WINDOWS`).

- Ez az IAM role-t egy **automatikusan képzett** Kubernetes identitáshoz köti: a username `system:node:<a node neve>`, a group `system:nodes`. Ezt nem neked kell kitalálni.
- **Nem kell hozzá access policy és nem kell RBAC:** a `system:nodes` group jogait a Kubernetes beépített **Node Authorizer**-e adja, a **NodeRestriction** admission pedig biztosítja, hogy egy kubelet **csak a saját node-ja** objektumait és a rá ütemezett podokat kezelhesse (egy feltört node ne tudja a többit manipulálni).
- **Managed node groupnál az EKS ezt magától létrehozza**; **Karpenternél és self-managed node-oknál neked kell**, különben az új node-ok elindulnak az EC2-ben, de **sosem lesznek `Ready`-k** (a kubelet `401`-et kap).

```hcl
resource "aws_eks_access_entry" "karpenter_nodes" {
  cluster_name  = aws_eks_cluster.this.name
  principal_arn = aws_iam_role.karpenter_node.arn
  type          = "EC2_LINUX"                  # nincs hozzá access policy association
}
```

### 8.4 A node védelme: IMDSv2 és a hop limit

A node role jogai **nem valók a podoknak**: ha egy pod eléri az IMDS-t, a node role kulcsát kapja meg, és vele minden ECR repót olvashat, hálózati interfészeket kezelhet stb. Ezt a launch template két beállítása akadályozza meg:

```hcl
resource "aws_launch_template" "node" {
  # ...
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"   # csak IMDSv2 (session tokennel), az SSRF támadások ellen
    http_put_response_hop_limit = 1            # a session token válasza nem jut el a podokig
  }
}
```

- **IMDSv2** (`http_tokens = "required"`): a metadata csak egy előzetesen kért **session tokennel** olvasható. Ez véd az **SSRF** (Server-Side Request Forgery) ellen, ahol egy sebezhető alkalmazást rávesznek, hogy egy sima `GET`-tel kiolvassa a kulcsot.
- **Hop limit 1:** a konténerek a node-hoz képest egy „ugrással” (hop) arrébb vannak, így a session token válasza nem jut el hozzájuk. A node és a `hostNetwork`-ön futó system podok (pl. a VPC CNI, a Pod Identity agent) továbbra is elérik.
- **A kettő együtt véd:** IMDSv1 mellett egy pod token nélkül is olvashatna, és a hop limit nem segítene.

Karpenternél ugyanezt az `EC2NodeClass` `metadataOptions` mezője állítja (az alapértéke a Karpenter újabb verzióiban már a szigorú beállítás; ellenőrizd a verziódnál).

_Miért fontos ez a gyakorlatban (a 6.2 credential lánccal együtt):_ ha egy podnál elírod a Pod Identity associationt, az SDK továbbmegy a láncon az IMDS-ig. Hop limit 1 mellett ez **timeouttal azonnal elbukik**, és a hiba kiderül; nélküle a pod **csendben a node role-lal** futna, túl széles jogokkal.

**Bottlerocket node-oknál egy plusz csapda a launch template-ben:** a Bottlerocketnek **két** kötete van: a `/dev/xvda` csak a (kicsi) OS, az image-ek és a konténerek a **`/dev/xvdb`** adatkötetre kerülnek (Amazon Linux 2023-nál minden a `/dev/xvda`-n van). Ha a rossz eszközt méretezed, semmi nem jelez hibát, csak az image-eknek szánt hely marad kicsi. _Példa a projektből:_

```hcl
locals {
  system_data_device = startswith(var.system_node_group.ami_type, "BOTTLEROCKET") ? "/dev/xvdb" : "/dev/xvda"
}
# a launch template block_device_mappings-ében: device_name = local.system_data_device
```

Karpenternél ugyanez az `EC2NodeClass`-ban: Bottlerocketnél **mindkét** kötetet érdemes megadni, mert ha a `blockDeviceMappings` meg van adva, az felülírja az alapértékeket.

```yaml
blockDeviceMappings:
  - deviceName: /dev/xvda          # Bottlerocket OS kötet (kicsi)
    ebs: { volumeSize: 4Gi, volumeType: gp3, encrypted: true, deleteOnTermination: true }
  - deviceName: /dev/xvdb          # adat kötet: image-ek, konténerek
    ebs: { volumeSize: 20Gi, volumeType: gp3, encrypted: true, deleteOnTermination: true }
```

**A hop limit 1 mellékhatása a controllereknél:** egy pod nem éri el az IMDS-t, így azt sem tudja onnan kiolvasni, **melyik régióban és melyik VPC-ben** fut. Több controller alapból az IMDS-ből venné ezeket, és nélkülük timeouttal nem indul el. Ezért explicit meg kell adni őket. _Példák a projektből:_

| Controller                   | Mit kell megadni a Helm értékekben |
| ---------------------------- | ---------------------------------- |
| AWS Load Balancer Controller | `region` és `vpcId`                |
| Karpenter                    | `controller.env`: `AWS_REGION`     |

Ez jó példa arra, hogyan hat vissza egy biztonsági döntés (hop limit 1) egy teljesen más komponens beállítására.

### 8.5 „Egyszer beállítom, és minden node megkapja?”

**Igen, csoportonként.** A node IAM role egy **node csoporthoz** tartozik, nem egyes node-okhoz:

- **Managed node group:** a `node_role_arn` a node group összes node-jára érvényes, a **később indulókra is** (skálázás, csere). Egyszer beállítod, és onnantól nincs vele teendő.
- **Karpenter:** az `EC2NodeClass` `role` mezője az adott NodeClass-ból indított **összes** node-ra érvényes.

**Ha egy node-csoportnak más jog kell** (pl. GPU node-ok, amiknek egy speciális S3 bucket kell): **új node role** egy **külön node groupnak vagy `EC2NodeClass`-nak**. Az új role ugyanazokat az alap AWS managed policykat kapja (ezek közösek), plusz az extrát. **De előbb kérdezd meg: valóban a node-nak kell, vagy egy podnak?** Szinte mindig a pod a válasz (9. fejezet): egy pod szintű role pontosabb, mert csak az az alkalmazás kapja meg, nem az összes, ami véletlenül arra a node-ra kerül. Node szintű extra jog élesben ritka (pl. egy node szintű agent, ami mégis a node role-ját használja).

**Minden külön node role-nak saját `EC2_LINUX` access entry** kell (kivéve managed node groupnál, ahol az EKS létrehozza).

### 8.6 Fargate (röviden)

Fargate-en nincs node, amit kezelnél; a podok egy **pod execution role**-lal indulnak (`eks-fargate-pods.amazonaws.com`), ami pl. az image letöltéshez kell, és az EKS ehhez is access entryt kezel (`FARGATE_LINUX` típus). Az alkalmazás saját AWS jogai Fargate-en **IRSA**-val mennek (a Pod Identity Fargate-en nem érhető el; ellenőrizd az aktuális állapotot).

---

## 9. Podok az AWS felé: IRSA és Pod Identity

### 9.1 Mikor kell egy podnak AWS jog?

Amikor a podban futó program **az AWS API-t hívja**. A gyakorlatban két csoport:

- **A platform komponensei** (controllerek és addonok): az AWS Load Balancer Controller (load balancereket hoz létre), a Karpenter (EC2-t indít), az EBS CSI driver (volume-okat hoz létre és csatol), az ExternalDNS (Route 53 rekordokat ír), a cert-manager (Route 53 a DNS-01 hitelesítéshez), az External Secrets Operator (Secrets Managerből olvas), egy log agent (CloudWatch Logs-ba ír).
- **A saját alkalmazásaid**, ha AWS szolgáltatást használnak: S3-ba feltöltés, DynamoDB, SQS üzenetek, Secrets Manager, SES e-mail küldés, Bedrock hívás.

Ha egy alkalmazás **nem** hív AWS-t (egy sima webszerver, ami egy adatbázishoz kapcsolódik jelszóval), **nem kell** neki IAM role.

**A cél mindkét esetben ugyanaz:** a pod **saját, szűk** IAM role-t kapjon, **ideiglenes** kulccsal, és ne a node role-t használja (6.2, 8.4). Erre két mechanizmus van: a régebbi **IRSA** és az újabb **Pod Identity**. Mindkettőnél **a ServiceAccount a horgony**: a role egy ServiceAccounthoz kötődik, és minden pod, ami azt a ServiceAccountot használja, megkapja.

### 9.2 IRSA (IAM Roles for Service Accounts)

**Röviden:** a pod a Kubernetestől kapott **ServiceAccount tokent** odaadja az AWS STS-nek, és cserébe ideiglenes AWS kulcsot kap egy IAM role-hoz. Ehhez az AWS-nek **meg kell bíznia a cluster által kiadott tokenekben**, ezt egy **IAM OIDC provider** biztosítja.

**Hasonlat:** egy külföldi személyi igazolvánnyal (a ServiceAccount token) kérsz kulcskártyát egy szállodában (az AWS-ben). A szálloda csak akkor fogadja el, ha ismeri a kiállító országot (az IAM OIDC provider), és a foglaláson pont a te neved szerepel (a trust policy `sub` condition-je).

```mermaid
sequenceDiagram
    participant P as Pod (AWS SDK)
    participant K as kubelet
    participant STS as AWS STS
    participant OIDC as IAM OIDC provider (a cluster issuere)
    participant S3 as AWS API (pl. S3)
    K->>P: projected ServiceAccount token a podba (aud: sts.amazonaws.com)
    Note over P: a webhook beállította: AWS_ROLE_ARN, AWS_WEB_IDENTITY_TOKEN_FILE
    P->>STS: AssumeRoleWithWebIdentity(role ARN, token)
    STS->>OIDC: hiteles a token? (aláírás ellenőrzése az issuer kulcsaival)
    STS->>STS: trust policy: sub = system:serviceaccount:ns:sa? aud = sts.amazonaws.com?
    STS-->>P: ideiglenes AWS kulcs
    P->>S3: hívás az ideiglenes kulccsal
```

**A lépések, és ami mindegyikhez kell:**

1. **OIDC issuer:** minden EKS clusternek van egy OIDC issuer URL-je (pl. `https://oidc.eks.eu-west-1.amazonaws.com/id/ABC123…`), ahol közzéteszi a tokenek ellenőrzéséhez szükséges nyilvános kulcsokat. Ezt az EKS adja, nincs vele teendő.
2. **IAM OIDC provider** (`aws_iam_openid_connect_provider`): az issuert „bemutatja” az IAM-nek. **Clusterenként egy**, és ha egyszer megvan, minden IRSA-s role ezt használja.
3. **IAM role**, `Federated` trust policyval, `sts:AssumeRoleWithWebIdentity` actionnel, és **két condition-nel**: `:sub` = a pontos ServiceAccount, `:aud` = `sts.amazonaws.com`.
4. **ServiceAccount annotáció:** `eks.amazonaws.com/role-arn: <role ARN>`. Ebből tudja az EKS egy webhookja (a neve `pod-identity-webhook`, de az IRSA része), hogy a podba csatolja a tokent és beállítsa a környezeti változókat.
5. **A csere:** az AWS SDK a környezeti változókból tudja, hogy a tokennel kérjen kulcsot (6.2, 2. pont).

```hcl
# 2. Az IAM OIDC provider (clusterenként egyszer)
data "tls_certificate" "oidc" {
  url = aws_eks_cluster.this.identity[0].oidc[0].issuer
}

resource "aws_iam_openid_connect_provider" "eks" {
  url             = aws_eks_cluster.this.identity[0].oidc[0].issuer
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = [data.tls_certificate.oidc.certificates[0].sha1_fingerprint]   # újabb providerekben opcionális
}

locals {
  oidc_host = replace(aws_eks_cluster.this.identity[0].oidc[0].issuer, "https://", "")
}

# 3. A role trust policyja: CSAK a kube-system/aws-load-balancer-controller ServiceAccount
data "aws_iam_policy_document" "lbc_irsa_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.eks.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:sub"
      values   = ["system:serviceaccount:kube-system:aws-load-balancer-controller"]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "lbc" {
  name               = "my-cluster-aws-lbc"
  assume_role_policy = data.aws_iam_policy_document.lbc_irsa_trust.json
}

# 4. Az annotáció (itt a Helm chart értékeként)
resource "helm_release" "lbc" {
  # ...
  set = [
    { name = "serviceAccount.name", value = "aws-load-balancer-controller" },
    { name = "serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn", value = aws_iam_role.lbc.arn },
  ]
}
```

(A `data "tls_certificate"` a `tls` providerből jön, és csak a tanúsítvány ujjlenyomatát olvassa ki; semmi köze a forgalom titkosításához.)

### 9.3 Pod Identity (az újabb, ajánlott út EKS-en)

**Röviden:** ugyanaz a cél, egyszerűbben. Nincs OIDC provider és nincs annotáció; helyette egy **agent** fut minden node-on, és egy **pod identity association** (egy AWS API objektum) mondja meg: „ebben a clusterben, ebben a namespace-ben, ez a ServiceAccount ezt az IAM role-t kapja”.

```mermaid
sequenceDiagram
    participant P as Pod (AWS SDK)
    participant A as eks-pod-identity-agent (a node-on)
    participant EKS as EKS Auth API
    participant S3 as AWS API (pl. S3)
    Note over P: a webhook beállította: AWS_CONTAINER_CREDENTIALS_FULL_URI (az agent címe)
    P->>A: kulcsot kér (a ServiceAccount tokenjével)
    A->>EKS: AssumeRoleForPodIdentity
    EKS->>EKS: van association: cluster + namespace + ServiceAccount → role?
    EKS-->>A: ideiglenes kulcs (session tagekkel)
    A-->>P: ideiglenes kulcs
    P->>S3: hívás az ideiglenes kulccsal
```

**A lépések:**

1. **Az `eks-pod-identity-agent` addon** (clusterenként egyszer): egy DaemonSet minden node-on, `hostNetwork`-ön; a node role `AmazonEKSWorkerNodePolicy`-je tartalmazza a működéséhez szükséges jogot. A pod egy **link-local** címen éri el (nem az IMDS-en), ezért **hop limit 1 mellett is működik**.
2. **IAM role**, egy **általános** trust policyval: a `pods.eks.amazonaws.com` veheti fel, `sts:AssumeRole` + `sts:TagSession` actionnel. Nincs benne semmi cluster-specifikus, ezért **ugyanaz a role több clusterben is használható**.
3. **Pod identity association** (`aws_eks_pod_identity_association`): cluster + namespace + ServiceAccount → role ARN.

```hcl
# 1. Az agent (clusterenként egyszer)
resource "aws_eks_addon" "pod_identity" {
  cluster_name = aws_eks_cluster.this.name
  addon_name   = "eks-pod-identity-agent"
}

# 2. Egy általános trust policy, amit minden Pod Identity-s role használhat
data "aws_iam_policy_document" "pod_identity_trust" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "lbc" {
  name               = "my-cluster-aws-lbc"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_trust.json
}

# 3. Az association: KI (melyik ServiceAccount) kapja a role-t
resource "aws_eks_pod_identity_association" "lbc" {
  cluster_name    = aws_eks_cluster.this.name
  namespace       = "kube-system"
  service_account = "aws-load-balancer-controller"
  role_arn        = aws_iam_role.lbc.arn
}
```

**Egy fontos különbség a „ki”-ben:** IRSA-nál a role **trust policyja** szűkít a ServiceAccountra (`sub` condition); Pod Identitynél a trust policy általános, és a szűkítést az **association** végzi. Vagyis Pod Identitynél **a role önmagában bárkié lehetne**, és az dönti el, ki kapja, hogy kihez rendeled associationnel. Ezért az `eks:CreatePodIdentityAssociation` jog maga is érzékeny: aki ilyet létrehozhat, az bármelyik Pod Identity-s role-t bármelyik ServiceAccountnak odaadhatja. Egy association létrehozásához **`iam:PassRole`** is kell az adott role-ra (4.6), így ezzel szűkíthető, ki melyik role-t rendelheti hozzá.

### 9.4 IRSA vagy Pod Identity?

|                              | IRSA                                                                                      | Pod Identity                                     |
| ---------------------------- | ----------------------------------------------------------------------------------------- | ------------------------------------------------ |
| IAM OIDC provider            | Kell (clusterenként)                                                                      | Nem kell                                         |
| Trust policy                 | Cluster-specifikus (OIDC URL, `sub` / `aud`)                                              | Általános, több clusterben is használható        |
| Hol köti a ServiceAccounthoz | A trust policy condition-je + annotáció a ServiceAccounton                                | Az association (AWS API objektum)                |
| Plusz komponens              | Nincs                                                                                     | `eks-pod-identity-agent` addon                   |
| Hol működik                  | **Bármely** Kubernetesen, aminek publikus OIDC issuere van (pl. saját cluster, más felhő) | **Csak EKS-en** (EC2 node-okon; Fargate-en nem)  |
| Session tagek (ABAC-hoz)     | Nincsenek                                                                                 | Vannak (cluster, namespace, ServiceAccount neve) |
| SDK                          | Régóta támogatott                                                                         | Elég új SDK verzió kell                          |

**Ajánlás:** új EKS clusternél **Pod Identity**. IRSA-t akkor használj, ha egy komponens vagy egy régi SDK még nem támogatja a Pod Identityt, ha Fargate-en futsz, vagy ha nem EKS-en vagy. A kettő **egy clusterben együtt is működhet** (az egyik alkalmazás IRSA-val, a másik Pod Identityvel).

### 9.5 „Egyszer beállítom, és…?” A Pod Identity és az IRSA hatóköre

Ez a rész a leggyakoribb gyakorlati kérdésekre felel:

**A clusterenként egyszeri dolgok:** IRSA-nál az **IAM OIDC provider**, Pod Identitynél az **`eks-pod-identity-agent` addon**. Ezeket egyszer hozod létre, és utána minden alkalmazás használja.

**Alkalmazásonként egyszer:** egy **IAM role** (a szükséges policykkal) és egy **kötés** a ServiceAccounthoz (Pod Identitynél association, IRSA-nál trust condition + annotáció).

**Utána automatikus:**

- **Minden pod, ami azt a ServiceAccountot használja**, megkapja a role-t: a Deployment összes replikája, az újraindult és az új podok, akármelyik node-ra kerülnek. Skálázásnál semmi teendő.
- **Az új node-ok is:** a mechanizmus nem a node-hoz kötődik (a Pod Identity agent DaemonSet minden új node-on magától elindul).
- **A kulcsok megújítása** is automatikus (az SDK lejárat előtt újat kér).

**Ha egy másik alkalmazásnak is AWS jog kell:** **saját ServiceAccount + saját role**. Ne tedd ugyanabba a ServiceAccountba, és ne bővítsd az első alkalmazás role-ját, mert akkor mindkettő megkapná a másik jogait.

**Ha egy alkalmazásnak a meglévő mellé egy kicsit több jog kell** (pl. eddig csak olvasta az S3-at, most SQS-be is ír): **ugyanazt a role-t bővíted** (egy plusz policy vagy statement), mert ugyanarról az alkalmazásról van szó. A role-t nem kell újra létrehozni, és a podokat sem kell újraindítani: az ideiglenes kulcs nem viszi magával a jogokat, az IAM **minden kérésnél** a role aktuális policyjait értékeli ki, így az új jog néhány másodperc (az IAM terjedési ideje) után a már futó podokra is érvényes.

**Ha ugyanabban az alkalmazásban egy részfeladatnak más jog kell** (pl. egy CronJob, ami backupot készít, és írnia kell egy bucketbe, amit a fő alkalmazás csak olvas): **külön ServiceAccount + külön role** a CronJobnak. A ServiceAccount a „ki”, így a különböző jogú részek külön identitást kapnak.

**Ha több alkalmazásnak szinte ugyanaz kell** (pl. mindegyik a saját S3 prefixét írja): két út van:

- **külön role mindegyiknek**, de ugyanaz a **customer managed policy** csatolva, és egy kis saját rész (ez a legátláthatóbb);
- **egy közös role** Pod Identityvel, **ABAC**-kal (Attribute-Based Access Control: jogok a session tagek alapján): a Pod Identity a kulcshoz session tageket csatol (a cluster, a namespace és a ServiceAccount nevét), és a policy hivatkozhat rájuk, pl. „mindenki csak a saját namespace-ének megfelelő S3 prefixet írhatja”. Ez kevesebb role-t jelent, de nehezebb átlátni; a tag neveket ellenőrizd a dokumentációban.

```json
{
  "Effect": "Allow",
  "Action": ["s3:GetObject", "s3:PutObject"],
  "Resource": "arn:aws:s3:::my-app-data/${aws:PrincipalTag/kubernetes-namespace}/*"
}
```

### 9.6 Addonok és IAM

Egy EKS **managed addon** azt jelenti, hogy az AWS kezeli a **telepítését és a verzióját**. A Kubernetes oldali jogokat (ServiceAccount, RBAC) az addon magával hozza; az **AWS oldali jogot neked kell megadni**, ha az addon AWS-t hív: az `aws_eks_addon` `pod_identity_association` blokkjával (vagy IRSA-val a `service_account_role_arn` mezővel).

| Addon                               | Hív AWS-t?              | Mit adj neki                                                                                                                                                                                         |
| ----------------------------------- | ----------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `coredns`                           | Nem                     | Semmit                                                                                                                                                                                               |
| `kube-proxy`                        | Nem                     | Semmit                                                                                                                                                                                               |
| `metrics-server`                    | Nem                     | Semmit                                                                                                                                                                                               |
| `vpc-cni` (az `aws-node` DaemonSet) | Igen: ENI-k és IP címek | Alapból a node role-lal megy (`AmazonEKS_CNI_Policy` a node role-on). **Best practice:** saját role Pod Identityvel (`aws-node` ServiceAccount, `kube-system`), és a policy levétele a node role-ról |
| `eks-pod-identity-agent`            | Igen                    | Semmit külön: a node role `AmazonEKSWorkerNodePolicy`-je elég                                                                                                                                        |
| `aws-ebs-csi-driver`                | Igen: EBS volume-ok     | **Kötelező** saját role: `AmazonEBSCSIDriverPolicy` (`ebs-csi-controller-sa`); nélküle a PersistentVolumeClaim `Pending` marad                                                                       |
| `aws-efs-csi-driver`                | Igen: EFS               | Saját role: `AmazonEFSCSIDriverPolicy`                                                                                                                                                               |
| `amazon-cloudwatch-observability`   | Igen: CloudWatch        | Saját role: `CloudWatchAgentServerPolicy`                                                                                                                                                            |

```hcl
resource "aws_iam_role" "ebs_csi" {
  name               = "my-cluster-ebs-csi"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_trust.json
}

resource "aws_iam_role_policy_attachment" "ebs_csi" {
  role       = aws_iam_role.ebs_csi.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}

resource "aws_eks_addon" "ebs_csi" {
  cluster_name = aws_eks_cluster.this.name
  addon_name   = "aws-ebs-csi-driver"
  pod_identity_association {
    role_arn        = aws_iam_role.ebs_csi.arn
    service_account = "ebs-csi-controller-sa"
  }
  depends_on = [aws_eks_addon.pod_identity]     # az agent legyen ott előbb
}
```

**A ServiceAccount nevek nem tetszőlegesek:** az `aws-node` és az `ebs-csi-controller-sa` ServiceAccountot **maga az addon hozza létre** a `kube-system`-ben, fix névvel. Az association csak annyit mond: „ehhez a ServiceAccounthoz rendeld a role-t”. Egy elírás (`aws-nodee`) után a pod nem kap kulcsot, az SDK az IMDS-hez fordul, és hop limit 1 mellett timeoutol (9.7, 6.2); a `terraform plan` ezt **nem** fogja meg. A helyes nevet és az ajánlott policyt az AWS megmondja:

```bash
VER=$(aws eks describe-addon-versions --addon-name aws-ebs-csi-driver --kubernetes-version <verzió> \
  --query 'addons[0].addonVersions[0].addonVersion' --output text)
aws eks describe-addon-configuration --addon-name aws-ebs-csi-driver --addon-version "$VER" \
  --query 'podIdentityConfiguration'      # serviceAccount + recommendedManagedPolicies
```

**A sorrend, ha a VPC CNI saját role-t kap** (és a clusteren `bootstrap_self_managed_addons = false`, vagyis az EKS nem tesz fel magától CNI-t): amíg a `vpc-cni` addon nincs ott, a node-ok `NotReady`-k. _Példa a projektből (eks-platform-template, 3. fázis):_ az addonok két csoportban jönnek, és a node group közéjük kerül:

| Csoport                | Addonok                                           | Miért ott                                                                                 |
| ---------------------- | ------------------------------------------------- | ----------------------------------------------------------------------------------------- |
| a node group **előtt** | `eks-pod-identity-agent`, `vpc-cni`, `kube-proxy` | DaemonSetek: 0 node mellett is „készek”; a node-ok így már CNI-vel indulnak               |
| a node group **után**  | `coredns`, `aws-ebs-csi-driver`                   | Deploymentek: node kell nekik, különben az addon `DEGRADED`, és a Terraform timeoutig vár |

Az addon verziót egy data source adja (`data "aws_eks_addon_version"`, `most_recent = true`). A `kubernetes_version` itt a **változóból** jöjjön, ne a cluster attribútumából: a cluster még nem létezik, így az attribútum `known after apply` lenne, és a planben a verziók helyén is csak `known after apply` állna.

**Az EBS CSI driver nem hoz létre StorageClass-t.** Egy `PersistentVolumeClaim` (PVC, egy pod tárhely-kérése) `storageClassName` nélkül a **default** StorageClass-t kapja, ezért ezt neked kell megadni. A régebbi EKS clusterek a beépített `gp2`-t defaultnak jelölték, az újabbak **nem**: default nélkül minden ilyen PVC `Pending` marad (`no storage class is set`). _Az első éles futás pont ezt találta meg (17. fejezet): a `storage.tf` addig üres volt._ _Példa a projektből (platform root):_

```hcl
resource "kubernetes_storage_class_v1" "gp3" {
  metadata {
    name        = "gp3"
    annotations = { "storageclass.kubernetes.io/is-default-class" = "true" }
  }
  storage_provisioner    = "ebs.csi.aws.com"
  parameters             = { type = "gp3", encrypted = "true" }   # a paraméterek mindig stringek
  volume_binding_mode    = "WaitForFirstConsumer"                  # a volume a pod AZ-jában jön létre
  reclaim_policy         = "Delete"                                # élesben adatbázisnál gyakran "Retain"
  allow_volume_expansion = true
}
```

A `WaitForFirstConsumer` azért kell, mert egy EBS volume **egyetlen AZ-hoz** kötődik: ha a pod előtt jönne létre, kerülhetne olyan AZ-ba, ahol a pod nem tud futni, és a pod sosem tudná csatolni.

### 9.7 Gyakori hibák podoknál

- **Elírt ServiceAccount név vagy namespace** az associationben vagy a `sub` condition-ben → az SDK továbbmegy a credential láncon, és vagy a node role-lal hív, vagy (hop limit 1 mellett) timeouttal elbukik.
- **A pod nem azt a ServiceAccountot használja**, amire gondolsz: a `spec.serviceAccountName` hiányzik, és a `default`-ot kapja. Ellenőrzés: `kubectl get pod <pod> -o jsonpath='{.spec.serviceAccountName}'`.
- **Az association / annotáció a pod indulása után jött létre:** a kulcs beállítása a pod **létrehozásakor** történik (a webhook akkor teszi bele a környezeti változókat), ezért a már futó podokat **újra kell indítani** (`kubectl rollout restart`).
- **Régi SDK** Pod Identityvel: nem ismeri a `AWS_CONTAINER_CREDENTIALS_FULL_URI`-t. Frissíteni kell, vagy IRSA.

---

## 10. Külső rendszerek: OIDC federation (GitHub Actions és társai)

### 10.1 Az elv

Az IRSA mögötti ötlet általános: **az AWS megbízhat egy külső rendszer által kiadott OIDC tokenekben**, és cserébe ideiglenes kulcsot ad egy role-hoz. Így egy külső rendszernek (CI, másik felhő, egy másik Kubernetes cluster) **nem kell AWS access key**, amit tárolni és cserélgetni kellene.

| Külső rendszer             | OIDC provider URL                        | A `sub` claim (kinek szól a token)                                                                                                                                                                      |
| -------------------------- | ---------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **GitHub Actions**         | `token.actions.githubusercontent.com`    | `repo:<owner>/<repo>:ref:refs/heads/main`, `repo:<owner>/<repo>:pull_request`, `repo:<owner>/<repo>:environment:prod`; **immutable subject** esetén `repo:<owner>@<owner ID>/<repo>@<repo ID>:…` (lent) |
| **Egy EKS cluster** (IRSA) | `oidc.eks.<régió>.amazonaws.com/id/<ID>` | `system:serviceaccount:<ns>:<sa>`                                                                                                                                                                       |
| GitLab CI                  | `gitlab.com` (vagy a saját példány)      | `project_path:<group>/<project>:ref_type:branch:ref:main`                                                                                                                                               |

### 10.2 GitHub Actions → AWS → EKS: a teljes lánc

Egy CI pipeline, ami Terraformot futtat vagy Helm chartot telepít egy EKS clusterbe, **két hídon** megy át:

```mermaid
flowchart LR
    GH["GitHub Actions workflow<br/>(permissions: id-token: write)"] -- "1. OIDC token" --> STS["AWS STS"]
    STS -- "2. trust policy: repo és branch stimmel?<br/>→ ideiglenes kulcs a CI role-hoz" --> GH
    GH -- "3. AWS API: Terraform, ECR push<br/>(a CI role IAM policyjai)" --> AWS["AWS API"]
    GH -- "4. kubectl / helm: aws eks get-token<br/>a CI role-lal → access entry" --> K8S["EKS Kubernetes API"]
```

1. **OIDC provider a GitHubnak** (accountonként **egy**; megosztott accountban előbb ellenőrizd, hogy létezik-e már: `aws iam list-open-id-connect-providers`).
2. **A CI role trust policyja** a GitHub providerben bízik, a `sub` condition-nel szűkítve a **konkrét repóra és branchre**.
3. **A CI role permission policyjai**: amit a pipeline az AWS-ben csinál (ECR push, Terraform esetén sokkal több).
4. **Access entry a CI role-ra** az EKS-ben, ha a pipeline a clusterbe is telepít (`kubectl`, `helm`), egy access policyval.

```hcl
resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

data "aws_iam_policy_document" "ci_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"              # pontos egyezés; StringLike csak *-os mintához kell (pl. "repo:SziNo/infra-code:*")
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:SziNo/infra-code:ref:refs/heads/main"]   # CSAK ez a repó és branch
    }
  }
}

resource "aws_iam_role" "ci_deploy" {
  name               = "gha-infra-deploy"
  assume_role_policy = data.aws_iam_policy_document.ci_trust.json
}

# A CI role a clusterben is admin (Helm chartokat telepít)
resource "aws_eks_access_entry" "ci" {
  cluster_name  = aws_eks_cluster.this.name
  principal_arn = aws_iam_role.ci_deploy.arn
  type          = "STANDARD"
}

resource "aws_eks_access_policy_association" "ci" {
  cluster_name  = aws_eks_cluster.this.name
  principal_arn = aws_eks_access_entry.ci.principal_arn
  policy_arn    = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
  access_scope { type = "cluster" }
}
```

A workflow oldalon: `permissions: id-token: write`, és `aws-actions/configure-aws-credentials` a `role-to-assume`-mal; utána a `kubectl` és a `helm` az `aws eks update-kubeconfig` után ugyanúgy működik, mint a gépeden.

**Mikor mit adj a CI-nak:**

- **Egy alkalmazás repó** (build, ECR push): **csak ECR push** jog, a konkrét repóra; a clusterhez nem kell hozzáférés, ha a deploy egy másik pipeline-ban vagy GitOps-szal (ArgoCD) történik.
- **Az infra repó** (Terraform): széles AWS jog (gyakran admin) **és** cluster admin access entry; ezért a trust policyt **csak a védett `main` branchre** engedd, és a PR-okra (plan) egy külön, **csak olvasási jogú** role-t használj.
- **Egy deploy pipeline**, ami csak egy namespace-be telepít: access entry `AmazonEKSEditPolicy`-vel, `namespace` scope-pal.

**A `sub` és a GitHub environment:** ha egy job egy GitHub **environment**-et használ (`environment: production`), a token `sub` mezője **nem** a branch lesz, hanem `repo:<owner>/<repo>:environment:production`. Az environmentre kötelező jóváhagyó állítható, ezért az apply role-t érdemes az environmenthez kötni, nem a branchhez: így egy apply csak jóváhagyás után fut.

**A GitHub immutable subject:** egy repón be lehet kapcsolva (az újabb repóknál ez az alapértelmezés), hogy a token `sub` mezőjében a nevek mellett a **numerikus azonosítók** is szerepeljenek: `repo:my-org@123456/my-repo@987654321:pull_request`. Miért biztonságosabb: ha egy repót átneveznek vagy törölnek, és valaki ugyanazzal a névvel újat hoz létre, a csak név alapú trust policy az **új** repót is beengedné; az azonosító viszont nem ismétlődik. A `StringEquals` pontos egyezést kér, ezért a régi formát váró trust policy **minden** tokent elutasít (`Not authorized to perform sts:AssumeRoleWithWebIdentity`). Lekérdezés:

```bash
gh api repos/<owner>/<repo>/actions/oidc/customization/sub
# {"use_default": true, "use_immutable_subject": true, "sub_claim_prefix": "repo:<owner>@<id>/<repo>@<id>"}
```

A trust policyban tehát nem a repó nevét érdemes összerakni, hanem azt a **prefixet**, amit a GitHub ténylegesen küld. _A projektben:_ a `github_oidc_subject_prefix` változó, és az `apply-all.sh` az apply előtt összeveti a `gh api` válaszával (17. fejezet).

_Példa a projektből (eks-platform-template, 4. fázis): három CI role, három helyzet:_

| Role                     | `sub`                                | AWS jog                                                                                                              | Cluster                                                  |
| ------------------------ | ------------------------------------ | -------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------- |
| `<project>-gha-plan`     | `repo:<repo>:pull_request`           | `ReadOnlyAccess` + inline jog a `*.tflock` írására (a `use_lockfile` miatt a plan is ír egy lock fájlt)              | –                                                        |
| `<project>-gha-apply`    | `repo:<repo>:environment:production` | `AdministratorAccess`; a védelem a **trust policyban** van (csak ez a repó, csak az environmentből, jóváhagyás után) | – (a 4. fázisban access entry + ClusterAdmin volt; lent) |
| `<project>-gha-ecr-push` | `repo:<repo>:ref:refs/heads/main`    | inline: `ecr:GetAuthorizationToken` (`"*"`, nem szűkíthető), a feltöltő actionök csak a projekt repóinak ARN-jeire   | –                                                        |

**Miért nincs access entryje az apply role-nak (6. fázis óta)?** Az EKS API publikus végpontja csak a saját IP-det engedi (`public_access_cidrs`), így egy GitHub runner el sem éri; a CI csak az infra rootot futtatja (az AWS API-kat), a platform rootot (Helm, Kubernetes objektumok) helyben futtatod. Egy jog, amit a role nem tud és nem is akar használni, csak kockázat. Ha a CI-nak később a clusterbe is telepítenie kell, két dolog kell együtt: a végpont elérhetősége (pl. privát végpont és egy runner a VPC-ben) és az access entry visszaadása (7.6 mintája).

(Ha a `<repo>` itt `<owner>/<repo>`, az immutable subjectnél `<owner>@<id>/<repo>@<id>`: lásd fent.)

**Miért véd a `sub` egy public repónál is?** Ha valaki forkolja a repót (`hacker/eks-platform-template`), a forkjában futó workflow tokenjének `sub`-ja `repo:hacker/eks-platform-template:…` lesz, ez nem egyezik a `StringEquals` conditionnel, ezért az STS elutasítja. (Ráadásul a fork PR-okból futó workflow-k alapból nem is kérhetnek OIDC tokent a cél repó nevében.)

**Ha az OIDC provider már létezik az accountban** (pl. egy másik projektből), még egyet nem lehet létrehozni. A minta: `count`-tal vagy létrehozod, vagy egy data source-szal megkeresed, és a `one()` adja vissza az ARN-t:

```hcl
resource "aws_iam_openid_connect_provider" "github" {
  count          = var.create_oidc_provider ? 1 : 0
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}
data "aws_iam_openid_connect_provider" "github" {
  count = var.create_oidc_provider ? 0 : 1
  url   = "https://token.actions.githubusercontent.com"
}
locals {
  oidc_provider_arn = var.create_oidc_provider ? one(aws_iam_openid_connect_provider.github[*].arn) : one(data.aws_iam_openid_connect_provider.github[*].arn)
}
```

A megkeresett provider nincs a saját state-edben: a `destroy` nem törli (jó), de ha a tulajdonos projektje törli, a CI role-jaid is működésképtelenné válnak.

**Az első apply mindig helyben fut.** A CI role-okat (és a GitHub OIDC providert) maga a Terraform hozza létre. Amíg ezek nem léteznek, a GitHub Actions nem tud mit felvenni: újabb tyúk-tojás helyzet. A sorrend ezért: az első applyt **helyben**, a saját (admin) identitásoddal futtatod, utána a role ARN-eket (`terraform output`) GitHub repository variable-ökbe teszed, és onnantól a CI veszi át a planeket és az applyokat.

### 10.3 Másik account role-jának felvétele (cross-account)

Gyakori élesben: a CI egy „tools” accountban fut, és a „prod” accountban kell dolgoznia. Ilyenkor a prod accountban van egy role, aminek a trust policyja egy `AWS` principallal **a tools account CI role-ját** engedi (`sts:AssumeRole`), és a CI először a saját role-ját veszi fel, majd onnan a prod role-t (role chaining; ilyenkor a második session legfeljebb 1 óráig érvényes, a role `max_session_duration` beállításától függetlenül). A prod cluster access entryje a **prod role**-ra mutat. Ugyanez a minta, ha egy embernek több accounthoz kell hozzáférnie.

---

## 11. Valós projektekben: ki mit kap

Ez a táblázat egy tipikus éles EKS projekt komponenseit mutatja: kinek kell **Kubernetes jog** (RBAC), kinek **AWS jog** (IAM role Pod Identityvel vagy IRSA-val), és milyen szűkítéssel. A „ki” mindig egy ServiceAccount (podoknál) vagy egy IAM role (embereknél, node-oknál, CI-nál).

### 11.1 Platform komponensek

| Komponens                                                          | Kubernetes jog (RBAC)                                                                                                                                                            | AWS jog (IAM, a ServiceAccounton)                                            | Tipikus policy és szűkítés                                                                                                                                 |
| ------------------------------------------------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **AWS Load Balancer Controller**                                   | Igen (a chart hozza): Service-ek, Ingressek, Gateway API objektumok figyelése, status írása                                                                                      | **Igen**                                                                     | A hivatalos JSON policy (customer managed); tag alapú szűkítés a saját load balancereire                                                                   |
| **Karpenter**                                                      | Igen (a chart hozza): podok, node-ok, NodePoolok                                                                                                                                 | **Igen**                                                                     | A hivatalos controller policy: EC2 indítás és leállítás (tag alapon), `iam:PassRole` **csak** a Karpenter node role-ra, SQS olvasás az interruption sorból |
| **EBS CSI driver** (addon)                                         | Igen (az addon hozza)                                                                                                                                                            | **Igen**                                                                     | `AmazonEBSCSIDriverPolicy`                                                                                                                                 |
| **EFS CSI driver** (addon)                                         | Igen                                                                                                                                                                             | **Igen**                                                                     | `AmazonEFSCSIDriverPolicy`                                                                                                                                 |
| **VPC CNI** (`aws-node`)                                           | Igen (az addon hozza)                                                                                                                                                            | Igen                                                                         | `AmazonEKS_CNI_Policy`: best practice saját role-on, nem a node-on                                                                                         |
| **ExternalDNS**                                                    | Igen (a chart hozza): Service-ek, Ingressek olvasása                                                                                                                             | **Igen**                                                                     | `route53:ChangeResourceRecordSets` **csak a konkrét hosted zone-ra**, + `ListHostedZones`, `ListResourceRecordSets`                                        |
| **cert-manager** (DNS-01, Route 53)                                | Igen (a chart hozza)                                                                                                                                                             | **Igen** (csak DNS-01-nél)                                                   | `route53:ChangeResourceRecordSets` a konkrét zone-ra, `route53:GetChange`                                                                                  |
| **External Secrets Operator**                                      | Igen (a chart hozza): Secretek létrehozása                                                                                                                                       | **Igen**                                                                     | `secretsmanager:GetSecretValue` **csak a projekt titkaira** (ARN prefix vagy tag alapján), + `kms:Decrypt`, ha saját KMS kulcs van                         |
| **Fluent Bit / CloudWatch agent**                                  | Igen: podok metaadatainak olvasása                                                                                                                                               | **Igen**                                                                     | `logs:CreateLogStream`, `logs:PutLogEvents` a projekt log groupjaira (vagy `CloudWatchAgentServerPolicy`)                                                  |
| **Prometheus** (saját)                                             | Igen: podok, node-ok, endpointok listázása                                                                                                                                       | Nem (ha helyben tárol) / Igen (Amazon Managed Prometheus: `aps:RemoteWrite`) | –                                                                                                                                                          |
| **Loki, Alloy, Grafana** (saját)                                   | Alloy: igen (podok listázása, `pods/log` olvasása); Loki: nem; Grafana: a dashboard-sidecarja ConfigMapeket olvas                                                                | Nem (ha helyben tárolnak) / Igen (Loki S3-ba írva: a bucketre szűkítve)      | a template-ben: 19. fejezet                                                                                                                                |
| **metrics-server, CoreDNS, kube-proxy**                            | Igen (az addon / chart hozza)                                                                                                                                                    | Nem                                                                          | –                                                                                                                                                          |
| **Gateway API megvalósítás** (Envoy Gateway, NGINX Gateway Fabric) | Igen (a chart hozza): Gateway API objektumok, Service-ek                                                                                                                         | Nem (az NLB-t az LB controller hozza létre a Service-ből)                    | –                                                                                                                                                          |
| **Argo CD** (GitOps)                                               | Igen: az application-controller gyakorlatilag cluster admin (ő telepít mindent); azt, hogy **egy alkalmazás** mit telepíthet, az Argo CD saját rétege, az **AppProject** szűkíti | Csak ha privát ECR Helm chartot vagy más AWS erőforrást olvas                | a template-ben: 20. fejezet                                                                                                                                |
| **Velero** (backup)                                                | Igen                                                                                                                                                                             | **Igen**                                                                     | S3 a backup bucketre, EC2 snapshot műveletek                                                                                                               |

**A minta:** egy controllernek gyakran **mindkét** jog kell, két külön kapun. Az LB controller az **RBAC**-kal látja, hogy létrejött egy Service vagy Ingress (Kubernetes API), és az **IAM role**-lal hozza létre a load balancert (AWS API). A chart az RBAC-ot magával hozza; az IAM role a te feladatod.

**A hivatalos policy verziója számít.** Az LB controller IAM policy JSON-ja a controllerrel együtt változik, ezért a chart verziója, az app verziója és a policy fájl együtt mozog. _Példa a projektből:_

```bash
helm repo add eks https://aws.github.io/eks-charts && helm repo update
LBC_APP_VERSION=$(helm search repo eks/aws-load-balancer-controller -o json | jq -r '.[0].app_version')
curl -fsSL -o modules/lb-controller/iam_policy.json \
  "https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/${LBC_APP_VERSION}/docs/install/iam_policy.json"
```

A Terraformban ebből customer managed policy lesz (`policy = file("${path.module}/iam_policy.json")`). Hosszú, saját policynál (pl. a Karpenter controllernél) ugyanez a gondolat: **vesd össze a használt verzió hivatalos sablonjával** (13.4).

**Két controller, ugyanolyan szerkezet, más feladat.** Az LB controller és a Karpenter független egymástól, csak ugyanúgy épülnek fel (controller pod, saját IAM role Pod Identityvel, Helm chart):

|                            | AWS Load Balancer Controller                                  | Karpenter                                       |
| -------------------------- | ------------------------------------------------------------- | ----------------------------------------------- |
| Mit figyel a Kubernetesben | `Service` (`LoadBalancer`), `Ingress`, Gateway API objektumok | **függő (Pending) podokat**, amiknek nincs hely |
| Mit hoz létre az AWS-ben   | **load balancert** (NLB, ALB)                                 | **EC2 példányokat** (node-okat)                 |
| Melyik „kapu” (2. fejezet) | a forgalom **bejut** a clusterbe                              | a podoknak legyen **hol futniuk**               |

### 11.2 Saját alkalmazások

| Alkalmazás                                                      | Kubernetes jog                                                           | AWS jog                                                                      |
| --------------------------------------------------------------- | ------------------------------------------------------------------------ | ---------------------------------------------------------------------------- |
| Egy web API, ami egy RDS / MongoDB adatbázist használ jelszóval | Nem (`automountServiceAccountToken: false`)                              | Nem (a jelszó egy Secretből jön, amit pl. az External Secrets tölt be)       |
| Egy szolgáltatás, ami S3-ba tölt fel                            | Nem                                                                      | **Igen**: saját role, `s3:PutObject` **csak a saját bucketjére / prefixére** |
| Egy worker, ami SQS sorból dolgozik                             | Nem                                                                      | **Igen**: `sqs:ReceiveMessage`, `sqs:DeleteMessage` **csak a saját sorára**  |
| Egy szolgáltatás, ami DynamoDB-t használ                        | Nem                                                                      | **Igen**: a konkrét tábla ARN-jére                                           |
| Egy saját operator / controller                                 | **Igen**: saját ServiceAccount, Role / ClusterRole a kezelt objektumokra | Csak ha AWS-t is hív                                                         |
| Egy batch Job, ami a clusterben takarít                         | **Igen**: szűk Role (pl. Jobok törlése egy namespace-ben)                | Nem                                                                          |

### 11.3 Emberek és gépek

| Ki                           | AWS jog                                                           | Cluster hozzáférés                                                                           |
| ---------------------------- | ----------------------------------------------------------------- | -------------------------------------------------------------------------------------------- |
| Platform adminok             | IAM role (SSO-n át) széles joggal                                 | access entry + `AmazonEKSClusterAdminPolicy`                                                 |
| Fejlesztők                   | IAM role szűk AWS joggal (pl. a saját ECR repóik, logok olvasása) | access entry + `AmazonEKSEditPolicy` a saját namespace-ükre, vagy `kubernetes_groups` + RBAC |
| Auditorok                    | Read-only IAM                                                     | access entry + `AmazonEKSViewPolicy`                                                         |
| Infra CI (Terraform)         | OIDC role széles joggal, csak `main`-ről                          | access entry + `AmazonEKSClusterAdminPolicy`                                                 |
| Alkalmazás CI (build)        | OIDC role: ECR push a saját repóra                                | Nem kell (ha GitOps telepít)                                                                 |
| Node-ok                      | node role: `AmazonEKSWorkerNodePolicy`, ECR pull, (SSM)           | `EC2_LINUX` access entry (managed node groupnál automatikus)                                 |
| „Break-glass” vészhozzáférés | Egy külön, MFA-hoz kötött admin role                              | access entry + cluster admin; a használata riasztást vált ki                                 |

---

## 12. Döntések: mikor melyiket, bővítés vagy új role

### 12.1 „Valaminek jog kell”: melyik mechanizmus?

```mermaid
flowchart TD
    Q1{"KI kezdeményez?"} -->|ember vagy CI| Q2{"MIT hív?"}
    Q1 -->|pod| Q3{"MIT hív?"}
    Q1 -->|node| N["node IAM role<br/>+ EC2_LINUX access entry (8)"]
    Q2 -->|AWS API| A1["IAM role + IAM policy<br/>(CI: OIDC federation, 10)"]
    Q2 -->|Kubernetes API| Q4{"Elég egy kész méret?<br/>(admin / edit / view)"}
    Q4 -->|igen| A2["access entry + access policy (7.2)"]
    Q4 -->|nem| A3["access entry kubernetes_groups<br/>+ RBAC Role/Binding (7.3)"]
    Q3 -->|AWS API| A4["saját ServiceAccount + IAM role<br/>Pod Identity (vagy IRSA) (9)"]
    Q3 -->|Kubernetes API| A5["saját ServiceAccount + RBAC (5)"]
    Q3 -->|mindkettő| A6["mindkettő: RBAC + Pod Identity<br/>(mint egy controller)"]
    Q3 -->|semmit| A7["nincs jog:<br/>automountServiceAccountToken: false"]
```

### 12.2 Bővítés vagy új role?

| Helyzet                                                            | Mit csinálj                                                                                                                           | Miért                                                                                                              |
| ------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------ |
| **Ugyanannak** az alkalmazásnak új AWS jog kell (pl. S3 mellé SQS) | **Bővítsd** a meglévő role-ját (új policy vagy statement)                                                                             | Ugyanaz az identitás; nem kell új role, nem kell új association                                                    |
| **Egy másik** alkalmazásnak ugyanaz a jog kell                     | **Új ServiceAccount + új role**, ugyanazt a customer managed policyt csatolva                                                         | Ha a role közös lenne, a két alkalmazás jogai összefolynának; ha később az egyiknek több kell, a másik is megkapná |
| Egy alkalmazás **egy részének** (pl. egy CronJobnak) más jog kell  | **Külön ServiceAccount + külön role** a résznek                                                                                       | A ServiceAccount a „ki”; a különböző jogú feladatok külön identitást kapnak                                        |
| **Minden node-nak** új jog kell (ritka)                            | **Bővítsd** a node role-t                                                                                                             | Minden node ugyanazt a role-t kapja; a változás az összesre azonnal érvényes                                       |
| **Csak egyes node-oknak** kell más jog                             | **Új node role** egy **külön node groupnak / `EC2NodeClass`-nak**, + `EC2_LINUX` access entry                                         | De előbb gondold végig: nem inkább egy pod szintű role kell?                                                       |
| Egy **embernek** több cluster jog kell                             | Más access policy vagy szélesebb scope; vagy egy új Kubernetes group + RBAC                                                           | Az access entry ugyanaz marad, csak a jogát változtatod                                                            |
| Egy **csapatnak** saját namespace kell                             | Egy új access entry a csapat IAM role-jára, `namespace` scope-pal                                                                     | Minden csapat a saját namespace-ében dolgozik                                                                      |
| Ugyanaz az alkalmazás **több clusterben** fut                      | Pod Identitynél **ugyanaz a role**, clusterenként egy association; IRSA-nál a trust policyba mindegyik cluster OIDC providere bekerül | A Pod Identity trust policyja általános                                                                            |

**Ökölszabály:** a role **az identitáshoz** tartozik (egy alkalmazás, egy feladat), nem a joghoz. Ha két dolognak „véletlenül” ugyanaz a joga, attól még két identitás. A közös jogot **policy szinten** oszd meg (customer managed policy), ne role szinten.

### 12.3 Access policy vagy RBAC, IRSA vagy Pod Identity: egy-egy mondatban

- **Access policy vagy RBAC?** Access policy, amíg az admin / edit / view méretek egyike pontosan elég; RBAC, ha ennél finomabb kell, vagy ha podnak adsz jogot (podnak mindig RBAC).
- **IRSA vagy Pod Identity?** Pod Identity új EKS clusternél; IRSA Fargate-en, nem EKS clusteren, vagy ha egy komponens még nem támogatja a Pod Identityt.
- **Node role vagy pod role?** Pod role, szinte mindig. A node role-ban csak az van, ami **a node működéséhez** kell.

---

## 13. Az alap EKS template jogosultsági terve (Karpenter, Gateway API)

Ez a fejezet egy **alap EKS template** jogosultsági rétegét rakja össze: ami **minden** EKS projektben kell, plusz a **Karpenter** (node méretezés) és egy **Gateway API** megvalósítás. Egy saját projekt (pet project) erre épül, és onnan látszik, mi az extra: jellemzően az alkalmazások saját role-jai (9.5) és a plusz controllerek (ExternalDNS, External Secrets, 11.1).

### 13.1 A teljes kép: minden identitás egy táblázatban

| #   | Identitás (ki)                                                       | Mechanizmus                                                                    | AWS jog                                                                                         | Kubernetes jog                                                                      | Clusterenként vagy alkalmazásonként?         |
| --- | -------------------------------------------------------------------- | ------------------------------------------------------------------------------ | ----------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------- | -------------------------------------------- |
| 1   | EKS control plane                                                    | **cluster IAM role** (`eks.amazonaws.com`)                                     | `AmazonEKSClusterPolicy`                                                                        | –                                                                                   | clusterenként egyszer                        |
| 2   | „System” node group (itt fut a Karpenter, a CoreDNS, a controllerek) | **node IAM role** + instance profile (az EKS hozza létre)                      | `AmazonEKSWorkerNodePolicy`, ECR pull, SSM                                                      | `EC2_LINUX` access entry (**az EKS hozza létre**)                                   | node groupenként                             |
| 3   | Karpenter által indított node-ok                                     | **Karpenter node role** + instance profile (a Karpenter hozza létre)           | ugyanaz, mint a 2.                                                                              | `EC2_LINUX` access entry (**neked kell**)                                           | `EC2NodeClass`-onként                        |
| 4   | Adminok (te)                                                         | IAM role / user → **access entry**                                             | – (a saját IAM jogaid)                                                                          | `AmazonEKSClusterAdminPolicy`                                                       | listából                                     |
| 5   | Infra CI (GitHub Actions)                                            | **OIDC federation** → IAM role (→ **access entry**, ha a clusterbe is telepít) | Terraformhoz széles jog                                                                         | `AmazonEKSClusterAdminPolicy`, ha telepít; _a projektben nincs (10.2)_              | egyszer                                      |
| 6   | Pod Identity agent                                                   | addon, a node role-lal                                                         | (a node role-ból)                                                                               | (az addon hozza)                                                                    | clusterenként egyszer                        |
| 7   | VPC CNI (`aws-node`)                                                 | **Pod Identity**                                                               | `AmazonEKS_CNI_Policy`                                                                          | (az addon hozza)                                                                    | egyszer                                      |
| 8   | EBS CSI driver                                                       | **Pod Identity**                                                               | `AmazonEBSCSIDriverPolicy`                                                                      | (az addon hozza)                                                                    | egyszer                                      |
| 9   | AWS Load Balancer Controller                                         | **Pod Identity**                                                               | a hivatalos LB controller policy                                                                | (a chart hozza)                                                                     | egyszer                                      |
| 10  | Karpenter controller                                                 | **Pod Identity**                                                               | a Karpenter controller policy (EC2, `iam:PassRole` a 3. role-ra, SQS)                           | (a chart hozza)                                                                     | egyszer                                      |
| 11  | Gateway API megvalósítás                                             | –                                                                              | nincs (az NLB-t a 9. hozza létre)                                                               | (a chart hozza)                                                                     | egyszer                                      |
| 12  | Fejlesztők (a pet projektben)                                        | access entry + `kubernetes_groups`                                             | –                                                                                               | RBAC: HTTPRoute-ok a saját namespace-ükben, Gateway nem (13.6)                      | csapatonként                                 |
| 13  | Saját alkalmazások                                                   | **Pod Identity**, ha AWS-t hívnak                                              | alkalmazásonként szűk policy                                                                    | általában nincs                                                                     | **alkalmazásonként**                         |
| 14  | metrics-server                                                       | addon                                                                          | nincs (csak a kubeleteket olvassa)                                                              | (az addon hozza)                                                                    | egyszer                                      |
| 15  | Observability: Prometheus, kube-state-metrics, Alloy, Grafana        | ServiceAccount + RBAC (a chartok hozzák)                                       | nincs (helyben tárolnak, gp3 köteten)                                                           | széles **olvasás**; Alloy: `pods/log` (19)                                          | egyszer, ha `enable_observability`           |
| 16  | Argo CD                                                              | ServiceAccount + RBAC (a chart hozza)                                          | nincs (nyilvános git repó)                                                                      | cluster admin közeli; az **AppProject** szűkíti, mit telepíthet egy alkalmazás (20) | egyszer, ha `enable_gitops`                  |
| 17  | A költségfigyelő Lambda függvények és ütemezőik                      | **service role-ok** (`lambda.amazonaws.com`, `scheduler.amazonaws.com`)        | olvasás + `sns:Publish` a saját topicra; az ütemező: `lambda:InvokeFunction` **egy** függvényre | –                                                                                   | accountonként, a clustertől függetlenül (18) |

Az 1–11. a **template**: minden projektben ugyanaz. A 14–17. a template **opcionális** része (kapcsolók). A 12–13. a **projektfüggő** rész.

### 13.2 Fájlszerkezet

```text
eks-template/
├── versions.tf          # aws, helm, kubernetes providerek, rögzített verziókkal
├── providers.tf         # a helm és a kubernetes provider az EKS-hez (exec: aws eks get-token)
├── variables.tf         # cluster_name, cluster_admin_principal_arns, github_repo …
├── network.tf           # VPC, subnetek (karpenter.sh/discovery és kubernetes.io/role/* tagekkel)
├── iam-cluster.tf       # 1. cluster role
├── eks.tf               # a cluster (authentication_mode = API) + system node group
├── iam-nodes.tf         # 2. system node role
├── access.tf            # 4–5. admin és CI access entryk
├── addons.tf            # 6–8. pod identity agent, vpc-cni, ebs-csi (role-okkal), coredns, kube-proxy
├── lb-controller.tf     # 9. role + association + helm_release
├── karpenter.tf         # 3. és 10. node role, controller role, access entry, SQS, helm, NodePool
├── gateway.tf           # 11. Gateway API CRD-k + megvalósítás (helm)
├── rbac.tf              # 12. fejlesztői Role-ok (kubernetes provider vagy YAML)
└── outputs.tf
```

Ez egy egyszerűsített, egy rootos vázlat. _A projektben (eks-platform-template) végül ez a szerkezet lett, és ennek okai vannak:_

```text
terraform/
├── bootstrap/          root: a state bucket (saját, helyi state)
├── infra/              root: VPC, EKS, node group, access entryk, addonok, ECR, GitHub OIDC
│   └── modules/        network, eks (cluster + node role + addonok + Pod Identity), ecr, github-oidc
├── platform/           root: aws + helm + kubernetes provider
│   ├── modules/
│   │   ├── lb-controller/          IAM policy (hivatalos JSON) + role + association + helm
│   │   ├── karpenter/              node role, EC2_LINUX entry, SQS, 6 policy, helm
│   │   │   └── charts/karpenter-nodes/   EC2NodeClass + NodePool (saját chart)
│   │   ├── observability/          (opcionális) Prometheus, Grafana, Loki, Alloy: csak RBAC, nincs IAM (19)
│   │   └── gitops/                 (opcionális) Argo CD + charts/gitops-apps: AppProject, ApplicationSet (20)
│   ├── charts/platform-gateway/    EnvoyProxy, GatewayClass, Gateway (saját chart)
│   ├── gateway.tf, storage.tf
│   └── providers.tf               exec: aws eks get-token (7.1)
└── account/            root: (opcionális) költségfigyelő: budget, anomália, két Lambda service role-okkal (18);
                        helyi state, a környezettől független életciklus
apps/                              a template-ben üres hely: a projekt saját kódja
k8s/apps/                          alkalmazásonként egy mappa, ezeket telepíti az Argo CD (20)
```

| Döntés                                                                          | Miért                                                                                                                                                        |
| ------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| **Három root** (bootstrap, infra, platform) testvérként                         | A `helm`/`kubernetes` provider csak létező clusterhez tud kapcsolódni (tyúk-tojás); a state bucket nem lehet ugyanannak a rootnak a része, amelyik használja |
| **Modul ott, ahol egységet zár be**                                             | Egy modul = egy komponens minden része (AWS jog + telepítés); a kicsik (StorageClass, gateway) lapos fájlok                                                  |
| **Modul szintű `count`** a Karpenterre (`count = var.enable_karpenter ? 1 : 0`) | Egy sor kapcsol ki 15+ resource-ot; nem kell minden resource-ra külön `count` és `[0]`. Ugyanígy az observability és a GitOps modul                          |
| **A költségfigyelő külön root** (`account/`)                                    | Más az életciklusa: akkor kell, amikor a környezet már nincs (vagy nem kellene, hogy legyen); a lebontás nem viheti magával                                  |
| **A chart a telepítő kód mellett**                                              | `modules/karpenter/charts/…` (a modul telepíti, így önálló egység), `platform/charts/…` (a root `gateway.tf` telepíti)                                       |
| Access entryk a **rootban** (`access.tf`)                                       | Ki fér hozzá a clusterhez: projektdöntés, egy pillantással látszódjon (7.6)                                                                                  |

### 13.3 A közös építőkövek

Egy általános Pod Identity trust policy, amit **minden** pod role használ, és egy segéd a role-ok rövidebb leírásához:

```hcl
# Minden Pod Identity-s role ugyanezt a trust policyt kapja (9.3)
data "aws_iam_policy_document" "pod_identity_trust" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

resource "aws_eks_addon" "pod_identity" {
  cluster_name = aws_eks_cluster.this.name
  addon_name   = "eks-pod-identity-agent"
}

# A platform komponensek role-jai egy mapből: név → ServiceAccount + AWS managed policyk.
# Egy új komponens = egy új sor (a saját policyval rendelkezők külön, lent).
locals {
  platform_pod_roles = {
    vpc-cni = {
      namespace       = "kube-system"
      service_account = "aws-node"
      policies        = ["arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy"]
    }
    ebs-csi = {
      namespace       = "kube-system"
      service_account = "ebs-csi-controller-sa"
      policies        = ["arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"]
    }
  }
}

resource "aws_iam_role" "platform" {
  for_each           = local.platform_pod_roles
  name               = "${var.cluster_name}-${each.key}"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_trust.json
}

resource "aws_iam_role_policy_attachment" "platform" {
  for_each = {
    for pair in flatten([
      for name, r in local.platform_pod_roles : [for p in r.policies : { key = "${name}|${p}", role = name, policy = p }]
    ]) : pair.key => pair
  }
  role       = aws_iam_role.platform[each.value.role].name
  policy_arn = each.value.policy
}
```

Az addonok ezeket a role-okat a `pod_identity_association` blokkjukban kapják (9.6); így a **node role-ról lekerülhet az `AmazonEKS_CNI_Policy`**.

### 13.4 Karpenter

**Mit kell a Karpenternek adni, és miért:**

| Elem                                         | Mi ez                                                                                   | Miért kell                                                                                                                                                                                   |
| -------------------------------------------- | --------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Karpenter node role**                      | Az általa indított node-ok IAM role-ja (mint a 8.2)                                     | Az új node-oknak ugyanúgy kell ECR pull, csatlakozás stb.                                                                                                                                    |
| **`EC2_LINUX` access entry** a node role-ra  | A node-ok Kubernetes identitása                                                         | Nélküle az új node-ok sosem lesznek `Ready`-k (8.3)                                                                                                                                          |
| **Karpenter controller role** (Pod Identity) | A Karpenter pod AWS jogai                                                               | EC2 példányokat indít és állít le (tag alapon szűkítve), launch template-eket kezel, instance profile-t hoz létre a node role-ból, és **`iam:PassRole`**-t kap **csak a node role-ra** (4.6) |
| **SQS sor + EventBridge szabályok**          | Az AWS értesítései (spot megszakítás, karbantartás, állapotváltozás) egy sorba kerülnek | A Karpenter előre tudja, ha egy node-ot el fognak venni, és időben átteszi a podokat; a controller role-nak olvasnia kell a sort                                                             |
| **Egy kis, fix managed node group**          | Ahol maga a Karpenter fut                                                               | A Karpenter nem futhat a saját maga által indított node-on (tyúk-tojás)                                                                                                                      |

**A legegyszerűbb, ha a `terraform-aws-modules/eks` modul Karpenter almodulját használod**, mert a controller policy hosszú, és verziónként változik. Ez a fenti elemeket mind létrehozza:

```hcl
module "karpenter" {
  source  = "terraform-aws-modules/eks/aws//modules/karpenter"
  version = "<rögzített verzió>"           # a pontos input neveket ennek a verziónak a README-jében ellenőrizd

  cluster_name = aws_eks_cluster.this.name

  # A controller: Pod Identity association a karpenter ServiceAccountra
  namespace                       = "kube-system"
  create_pod_identity_association = true

  # A node role: az alap policyk mellé SSM a hibakereséshez
  node_iam_role_additional_policies = {
    ssm = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
  }
  # A modul létrehozza: controller role + policy, node role, EC2_LINUX access entry,
  # SQS interruption sor + EventBridge szabályok.
}

resource "helm_release" "karpenter" {
  name       = "karpenter"
  namespace  = "kube-system"
  repository = "oci://public.ecr.aws/karpenter"
  chart      = "karpenter"
  version    = "<rögzített verzió>"

  set = [
    { name = "settings.clusterName",       value = aws_eks_cluster.this.name },
    { name = "settings.interruptionQueue", value = module.karpenter.queue_name },
    { name = "serviceAccount.name",        value = "karpenter" },   # = az association ServiceAccountja
  ]
  depends_on = [aws_eks_node_group.system, aws_eks_addon.pod_identity]
}
```

Az `EC2NodeClass` a **node role nevére** hivatkozik; innen tudja a Karpenter, milyen role-lal indítsa a node-okat (és ehhez kell az `iam:PassRole`):

```yaml
apiVersion: karpenter.k8s.aws/v1
kind: EC2NodeClass
metadata:
  name: default
spec:
  role: my-cluster-karpenter-node            # module.karpenter.node_iam_role_name
  amiSelectorTerms:
  - alias: al2023@latest
  subnetSelectorTerms:
  - tags: { karpenter.sh/discovery: my-cluster }
  securityGroupSelectorTerms:
  - tags: { karpenter.sh/discovery: my-cluster }
  metadataOptions:                            # 8.4: a podok ne érjék el a node role-t
    httpTokens: required
    httpPutResponseHopLimit: 1
```

**Ha egy NodePoolnak más node jog kell** (pl. GPU node-ok egy speciális bucketből olvasnak a node szintjén): egy **második `EC2NodeClass`** egy **második node role**-lal, annak is `EC2_LINUX` access entry, és a controller `iam:PassRole` jogát erre a role-ra is ki kell terjeszteni. (De először: tényleg a node-nak kell, nem egy podnak? 8.5.)

**Lebontás:** a Karpenter node-jai nincsenek a Terraform state-ben. A `terraform destroy` **előtt** töröld a NodePoolokat (`kubectl delete nodepools --all`), és várd meg, amíg a Karpenter leállítja a gépeit; különben a node-ok tovább futnak, és a VPC törlése elakad. (Ha a NodePool egy Helm release-ből jön, a release törlése sem vár a gépek leállítására, ezért ez a lépés akkor is kell.)

**Saját kóddal, modul nélkül** (_így készült a projektben_, tanulási céllal). Az ára: minden Karpenter frissítésnél össze kell vetni a policyt a hivatalos sablonnal. A darabok:

| Fájl         | Mit tartalmaz                                                                                                              | Fejezet       |
| ------------ | -------------------------------------------------------------------------------------------------------------------------- | ------------- |
| node         | külön node role (3 alap policy, CNI policy nélkül), `EC2_LINUX` access entry, discovery tag a cluster SG-n (`aws_ec2_tag`) | 8.2, 8.3, 8.5 |
| interruption | SQS sor + **queue policy** (resource-based, `events.amazonaws.com` küldhet, HTTPS kötelező) + 4 EventBridge szabály        | 4.3, 4.4      |
| controller   | 6 customer managed policy (a 6144 karakteres limit miatt, 4.3), controller role, Pod Identity association                  | 4.5, 4.6, 9.3 |
| helm         | a Karpenter chart (OCI: `oci://public.ecr.aws/karpenter`) + egy saját kis chart a NodePoolhoz                              | –             |

- **A cluster security groupot az EKS hozza létre**, ezért a discovery taget kívülről, `aws_ec2_tag`-gel tesszük rá: egyetlen taget kezel, anélkül hogy a Terraform átvenné az egész SG-t.
- **A queue policy csak a küldést engedi** (EventBridge). Az **olvasás** joga a controller role identity-based policyjában van; egy accounton belül elég, ha az egyik oldal engedi (4.4).
- **`iam:PassRole` csak a node role-ra, csak az EC2-nek** (`iam:PassedToService = ec2.amazonaws.com`).
- A controller a **system** node groupon fut (`nodeSelector`), és az `AWS_REGION`-t környezeti változóban kapja (8.4, hop limit).

**Így vetheted össze a saját policydat a hivatalossal** (ez a projektben két új statementet és a hat policyra bontást hozta elő):

```bash
curl -fsSL -o /tmp/karpenter-cfn.yaml \
  "https://raw.githubusercontent.com/aws/karpenter-provider-aws/v<verzió>/website/content/en/preview/getting-started/getting-started-with-karpenter/cloudformation.yaml"

# a statement nevek (Sid) összevetése; [A-Za-z0-9], mert az "EC2"-ben számjegy van
diff <(grep -oE '"?Sid"?: *"?[A-Za-z0-9]+' /tmp/karpenter-cfn.yaml | grep -oE '[A-Za-z0-9]+$' | sort -u) \
     <(grep -ohE 'sid += "[A-Za-z0-9]+"' modules/karpenter/*.tf | grep -oE '"[A-Za-z0-9]+"' | tr -d '"' | sort -u)

# melyik statement melyik hivatalos policyban van
awk '/^  [A-Za-z]+Policy:$/ {p=$1} /"Sid":/ {gsub(/[",]/, "", $2); print p, $2}' /tmp/karpenter-cfn.yaml
```

**A NodePool és az EC2NodeClass telepítése: a CRD csapda.** Ezek CRD-k, és a CRD-ket a Karpenter chart telepíti **ugyanabban az applyban**.

| Lehetőség                                                     | Mi a gond / előny                                                                                                            |
| ------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------- |
| `kubernetes_manifest`                                         | Már a **planben** keresi a CRD-t, ami még nincs a clusterben → az első plan elhasal                                          |
| `kubectl_manifest` (közösségi `kubectl` provider)             | Működik, de plusz, nem HashiCorp provider                                                                                    |
| **Saját kis Helm chart** + `helm_release` (_a projektben ez_) | A `helm_release` a planben nem ellenőriz CRD-t; az értékek a tfvars-ból jönnek; cluster nélkül tesztelhető (`helm template`) |

A NodePool hasznos beállításai: **`limits`** (CPU és memória felső korlát az egész poolra: költségvédelem egy elszabadult Deployment ellen), **`disruption.consolidationPolicy: WhenEmptyOrUnderutilized`** (üres vagy alulhasznált node-ok összevonása), **`expireAfter: 720h`** (30 naponta friss node, friss AMI-val).

**A spot és a service-linked role.** Az első spot indításhoz az accountban léteznie kell az `AWSServiceRoleForEC2Spot` **service-linked role**-nak: ezt az EC2 Spot szolgáltatás veszi fel, nem a Karpenter. Létrehozni az `iam:CreateServiceLinkedRole` joggal lehet, de a hivatalos Karpenter policy ezt **szándékosan nem** adja meg (egy accountszintű objektum nem egy cluster controller dolga). Ha hiányzik, a `CreateFleet` `AuthFailure.ServiceLinkedRoleCreationNotPermitted` hibát ad, és a Karpenter **csendben on-demandra vált** (21.1). A template `apply-all.sh`-ja ezért a build előtt ellenőrzi, és felajánlja a létrehozását (egyszer, ingyenes, az egész accountra szól):

```bash
aws iam get-role --role-name AWSServiceRoleForEC2Spot --query Role.Arn --output text   # NoSuchEntity = hiányzik
aws iam create-service-linked-role --aws-service-name spot.amazonaws.com
```

### 13.5 Gateway API

A Gateway API a Kubernetes Ingress utódja: egy **GatewayClass** (melyik megvalósítás), egy **Gateway** (a belépési pont: listenerek, TLS, mely namespace-ekből csatlakozhatnak route-ok) és **HTTPRoute**-ok (útvonalszabályok, az alkalmazások namespace-eiben). Két tipikus megvalósítás EKS-en, **eltérő jogosultsági igénnyel**:

| Megvalósítás                                                                                       | Mi hozza létre a load balancert                               | Jogosultság                                                                                                                                                                       |
| -------------------------------------------------------------------------------------------------- | ------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Clusteren belüli proxy** (Envoy Gateway, NGINX Gateway Fabric) egy `LoadBalancer` Service mögött | Az **LB controller** egy **NLB**-t a proxy Service-éhez       | A megvalósítás **csak RBAC**-ot kap (a chart hozza); AWS jogot nem. Az AWS jog az LB controlleré (a táblázat 9. sora)                                                             |
| **AWS Load Balancer Controller** Gateway API támogatással (újabb verziókban)                       | Az LB controller közvetlenül **ALB**-t (HTTPRoute) vagy NLB-t | Az LB controller meglévő IAM role-ja; a Gateway API funkciót a chartban kell bekapcsolni (ellenőrizd a verziód dokumentációjában, és hogy a policy JSON-ja is az aktuális legyen) |

Az első esetben a **Gateway API megvalósítás nem kap IAM role-t**: nem hív AWS-t, csak a Kubernetes objektumokat figyeli és a proxyt konfigurálja. Ez jó példa arra, hogy **nem minden controllernek kell AWS jog**: csak annak, ami ténylegesen AWS erőforrást kezel.

```hcl
# 1. A Gateway API CRD-k (a kubernetes-sigs/gateway-api standard channel), pl. kubectl apply-jal vagy egy chartból
# 2. A megvalósítás (váz: a chart nevét, repóját, értékeit a választott megvalósítás dokumentációjából vedd)
resource "helm_release" "gateway" {
  name             = "gateway"
  namespace        = "gateway-system"
  create_namespace = true
  repository       = "<a megvalósítás Helm repója>"
  chart            = "<a megvalósítás chartja>"
  version          = "<rögzített verzió>"
  depends_on       = [helm_release.lbc]       # lebontáskor ez törlődik előbb, így az LB controller még törölni tudja az NLB-t
}
```

_Példa a projektből: Envoy Gateway egy NLB mögött._ Az Envoy Gateway chartja (`oci://docker.io/envoyproxy`, `gateway-helm`) a Gateway API CRD-ket is telepíti, ezért a saját objektumaink (ugyanúgy, mint a Karpenter NodePoolja) egy kis saját chartból jönnek, **utána**. A lényeg az `EnvoyProxy` objektum: ezzel kapja meg a proxy `LoadBalancer` Service-e azokat az annotációkat, amikből az **LB controller** NLB-t hoz létre:

```yaml
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: EnvoyProxy
metadata: { name: nlb, namespace: gateway }
spec:
  provider:
    type: Kubernetes
    kubernetes:
      envoyService:
        annotations:
          service.beta.kubernetes.io/aws-load-balancer-type: external          # az LB controller kezeli
          service.beta.kubernetes.io/aws-load-balancer-nlb-target-type: ip      # egyenesen a pod IP-kre (VPC CNI)
          service.beta.kubernetes.io/aws-load-balancer-scheme: internet-facing  # public subnetek (role/elb tag)
---
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata: { name: envoy }
spec:
  controllerName: gateway.envoyproxy.io/gatewayclass-controller
  parametersRef: { group: gateway.envoyproxy.io, kind: EnvoyProxy, name: nlb, namespace: gateway }
```

**Hol fut a proxy?** A `Gateway` objektum a `gateway` namespace-ben van, a proxy maga (a Deployment és a `LoadBalancer` Service, amiből az NLB lesz) viszont **nem**: az Envoy Gateway a **saját** namespace-ében, az `envoy-gateway-system`-ben futtatja (az LB controller is ezért nevezi az NLB-t `k8s-envoygat-…`-nak: `k8s-<namespace>-<service>`). _Az első éles futás mutatta meg (17. fejezet)._ Megkeresni: `kubectl get deploy,svc -A -l gateway.envoyproxy.io/owning-gateway-name=<a Gateway neve>`.

Hogy egy mező a használt verzióban létezik-e, cluster nélkül is ellenőrizhető: `helm show crds <chart> --version <verzió> | grep -c 'envoyService:'`. A `depends_on` egy **egész modulra** is mutathat (`depends_on = [module.lb_controller]`).

### 13.6 A Gateway API szerepei RBAC-kal: a platform csapat és a fejlesztők

A Gateway API-t **szerepkörökre** tervezték, és ezt az **RBAC** kényszeríti ki. Ez remek gyakorló példa arra, mikor kell `kubernetes_groups` + saját Role (7.3):

| Szerep                | Mit kezel                                              | Hogyan kapja                                                                      |
| --------------------- | ------------------------------------------------------ | --------------------------------------------------------------------------------- |
| Platform csapat       | `GatewayClass`, `Gateway` (a belépési pont, TLS)       | access entry + `AmazonEKSClusterAdminPolicy` (vagy egy szűkebb saját ClusterRole) |
| Alkalmazás fejlesztők | `HTTPRoute` a **saját namespace-ükben**, Gateway-t nem | access entry + `kubernetes_groups = ["team-a-devs"]` + az alábbi Role             |

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: route-editor
  namespace: team-a
rules:
- apiGroups: ["gateway.networking.k8s.io"]
  resources: ["httproutes"]
  verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
# Gateway és GatewayClass: szándékosan NINCS benne
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: team-a-route-editors
  namespace: team-a
subjects:
- kind: Group
  name: team-a-devs                          # az access entry kubernetes_groups értéke
  apiGroup: rbac.authorization.k8s.io
roleRef:
  kind: Role
  name: route-editor
  apiGroup: rbac.authorization.k8s.io
```

Mellé a fejlesztőknek általában a saját namespace-ükben a szokásos jogok is kellenek (Deploymentek, Service-ek): erre egy **második** Binding a beépített `edit` ClusterRole-ra ugyanebben a namespace-ben, vagy egy `AmazonEKSEditPolicy` access policy `namespace` scope-pal. A kettő összeadódik. (A beépített `edit` a Gateway API erőforrásaira nem feltétlenül terjed ki, ezért kell a `route-editor` külön.)

A **Gateway** oldalán az `allowedRoutes` mondja meg, mely namespace-ekből csatlakozhatnak route-ok; ha egy route egy **másik** namespace Service-ére hivatkozna, a cél namespace-nek egy **ReferenceGrant**-tel kell ezt engedélyeznie. Így a jogosultság nem csak RBAC-ban, hanem magukban a Gateway API objektumokban is megjelenik.

_Példa a projektből:_ a publikus Gateway **nem** fogad el route-ot bármelyik namespace-ből (`from: All`), csak a megjelöltekből. Így egy tetszőleges namespace nem tud útvonalakat „elvenni” a publikus belépési ponton:

```yaml
listeners:
  - name: http
    protocol: HTTP
    port: 80
    allowedRoutes:
      namespaces:
        from: Selector
        selector:
          matchLabels:
            gateway-access: "true"
```

Egy projekt namespace-e ezzel kapja meg a jogot: `kubectl label namespace <ns> gateway-access=true`. Label nélkül a HTTPRoute létrejön, de a Gateway nem fogadja el (a státuszában `Accepted: False`).

### 13.7 Mi jön hozzá egy saját (pet) projektben?

A template-en felül egy konkrét projektben jellemzően ezek kerülnek be, mind ugyanazzal a mintával:

1. **Alkalmazásonként**, ha AWS-t hív: egy IAM role (a közös `pod_identity_trust`-tal), a szűk policyja, és egy `aws_eks_pod_identity_association` az alkalmazás ServiceAccountjára. A Deploymentben `serviceAccountName: <app>`.
2. **Ha DNS kell:** ExternalDNS (RBAC a chartból, IAM role a konkrét hosted zone-ra).
3. **Ha HTTPS kell:** cert-manager (DNS-01-nél IAM role a hosted zone-ra), vagy ACM tanúsítvány az ALB-n (akkor az LB controller kezeli).
4. **Ha titkok kellenek:** External Secrets Operator (IAM role a projekt titkaira).
5. **Fejlesztői hozzáférés:** csapatonként access entry, namespace scope-pal, vagy `kubernetes_groups` + RBAC (13.6).
6. **Az alkalmazás CI-ja:** OIDC role ECR pushra (10.2).

A **template-hez** (1–11.) ilyenkor nem kell nyúlni: az új alkalmazások **mellé** kerülnek, a meglévő role-ok bővítése nélkül.

---

## 14. Hibakeresés

### 14.1 Tünet → ok → ellenőrzés

| Tünet                                                                                                                                                  | Valószínű ok                                                                                                                                                                                    | Ellenőrzés                                                                                                                                                                                                                          |
| ------------------------------------------------------------------------------------------------------------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `kubectl`: „You must be logged in to the server (Unauthorized)”                                                                                        | Nincs access entry az aktuális IAM identitásodra, vagy rossz AWS profillal vagy                                                                                                                 | `aws sts get-caller-identity` (ki vagy?), `aws eks list-access-entries` (rajta vagy?)                                                                                                                                               |
| `kubectl`: „… is forbidden: User … cannot list resource …”                                                                                             | Van access entry, de kevés a jog vagy rossz a scope                                                                                                                                             | `kubectl auth whoami`, `kubectl auth can-i --list -n <ns>`, `aws eks list-associated-access-policies`                                                                                                                               |
| Új node-ok `NotReady`, vagy meg sem jelennek a `kubectl get nodes`-ban                                                                                 | Hiányzik az `EC2_LINUX` access entry (Karpenter, self-managed)                                                                                                                                  | `aws eks list-access-entries`; a node-on a kubelet logja (SSM-mel: `journalctl -u kubelet`)                                                                                                                                         |
| `ImagePullBackOff` ECR image-nél                                                                                                                       | A **node role**-ból hiányzik az ECR pull jog, vagy másik accountban van a repó (repository policy kell)                                                                                         | `kubectl describe pod` → Events; a node role policyjai                                                                                                                                                                              |
| A podban `AccessDenied` egy AWS hívásnál                                                                                                               | A pod rossz role-lal hív (pl. a node role-lal), vagy a role policyja kevés                                                                                                                      | lent a 14.2                                                                                                                                                                                                                         |
| A podban timeout egy AWS hívásnál                                                                                                                      | A pod az IMDS-hez fordul (a Pod Identity / IRSA nem működik), és a hop limit 1 megfogja; vagy nincs kimenő hálózat (NAT, VPC endpoint)                                                          | lent a 14.2                                                                                                                                                                                                                         |
| PersistentVolumeClaim `Pending`                                                                                                                        | Az EBS CSI drivernek nincs role-ja                                                                                                                                                              | `kubectl describe pvc`; az `ebs-csi-controller` logja                                                                                                                                                                               |
| A Service / Ingress mögé nem jön létre load balancer                                                                                                   | Az LB controller role-ja hiányzik vagy rossz, vagy hiányoznak a subnet tagek                                                                                                                    | `kubectl logs -n kube-system deploy/aws-load-balancer-controller`                                                                                                                                                                   |
| A Karpenter nem indít node-ot                                                                                                                          | A controller role kevés (pl. `iam:PassRole` hiányzik a node role-ra), vagy a NodePool limitje betelt                                                                                            | `kubectl logs -n kube-system deploy/karpenter`; `kubectl describe nodepool`                                                                                                                                                         |
| A Karpenter csak on-demand node-ot indít, pedig a NodePool a spotot is engedi                                                                          | Hiányzik az `AWSServiceRoleForEC2Spot` service-linked role; a Karpenter policyja nem hozhatja létre (13.4, 21.1)                                                                                | `kubectl -n kube-system logs deploy/karpenter \| grep ServiceLinkedRole`; `aws iam get-role --role-name AWSServiceRoleForEC2Spot`                                                                                                   |
| A GitHub Actions: „Not authorized to perform sts:AssumeRoleWithWebIdentity”                                                                            | A trust policy `sub`-ja nem egyezik (más branch, PR, environment; vagy a repó **immutable subject**et küld: `owner@id/repo@id`, 10.2), vagy hiányzik az `id-token: write`                       | `gh api repos/<owner>/<repo>/actions/oidc/customization/sub` vs. `aws iam get-role --role-name <role> --query 'Role.AssumeRolePolicyDocument.Statement[].Condition'`; a provider audience-e: `aws iam get-open-id-connect-provider` |
| Új node-ok `NotReady`, a kubelet logjában „cni plugin not initialized”                                                                                 | Nincs CNI: `bootstrap_self_managed_addons = false` mellett a `vpc-cni` addon hiányzik, vagy a node group **előtte** jött létre; vagy a CNI role-ja / associationje rossz (elírt ServiceAccount) | `aws eks describe-addon --addon-name vpc-cni`; `kubectl get pods -n kube-system -l k8s-app=aws-node`; `aws eks list-pod-identity-associations`                                                                                      |
| Egy addon `DEGRADED`, a Terraform timeoutig vár                                                                                                        | Deployment alapú addon (pl. `coredns`, EBS CSI) a node group **előtt** jött létre, nincs hova ütemezni                                                                                          | `aws eks describe-addon --query 'addon.health'`; a sorrend a Terraformban (`depends_on`)                                                                                                                                            |
| A CloudWatch log group a `destroy` után is megmarad és számláz                                                                                         | Az EKS hozta létre magától („never expire”), nincs a state-ben                                                                                                                                  | A log groupot a cluster **előtt**, a pontos névvel (`/aws/eks/<cluster>/cluster`) Terraformból hozd létre                                                                                                                           |
| Az LB controller (vagy egy másik controller) podja nem indul, a logban timeout az IMDS felé                                                            | Hop limit 1 mellett nem éri el az IMDS-t, és onnan akarná kiolvasni a régiót / a VPC-t (8.4)                                                                                                    | Add meg a Helm értékekben: LB controller `region` + `vpcId`, Karpenter `AWS_REGION`                                                                                                                                                 |
| Az apply `LimitExceeded: Cannot exceed quota for PolicySize: 6144` hibával áll meg                                                                     | Egy managed policy túl hosszú (4.3); a `plan` ezt nem mutatja                                                                                                                                   | Bontsd több policyra felelősség szerint (mint a hivatalos Karpenter sablon)                                                                                                                                                         |
| A `destroy` után egy NLB megmarad és számláz                                                                                                           | Az LB controller előbb törlődött, mint a Service, amihez az NLB tartozott                                                                                                                       | `depends_on`: a gateway / a Service-ek az LB controller **után** jöjjenek létre (így előtte törlődnek)                                                                                                                              |
| A `destroy`-ban a VPC törlése percekig (akár a timeoutig) áll                                                                                          | Az LB controller **security groupjai** (`k8s-…`) bent maradtak: az NLB után, kicsit később törölné őket, de addigra őt is törölték (17. fejezet)                                                | `aws ec2 describe-security-groups --filters Name=vpc-id,Values=<vpc>`; a Gatewayt / Service-eket a controller **működése közben** töröld, és várd meg a `elbv2.k8s.aws/cluster` tagű SG-k eltűnését                                 |
| A `default_tags` tagjei (pl. `Project`, `Owner`) hiányoznak a node-okról, kötetekről, load balancerekről                                               | Ezeket nem a Terraform hozza létre, hanem egy controller vagy a node group (4.5)                                                                                                                | `aws resourcegroupstaggingapi get-resources --tag-filters Key=Owner,Values=<owner>`; a controller saját tag beállítása (4.5 táblázat)                                                                                               |
| A `destroy` után EC2 példányok futnak tovább, a VPC törlése elakad                                                                                     | A Karpenter node-jai nincsenek a state-ben (13.4)                                                                                                                                               | `kubectl delete nodepools --all`, és megvárni a node-ok eltűnését a `destroy` **előtt**                                                                                                                                             |
| PVC `Pending`, a podnak nincs tárhelye                                                                                                                 | Nincs **default** StorageClass, vagy a PVC egy nem létező class-t kér (9.6)                                                                                                                     | `kubectl get storageclass` (melyik a `(default)`); `kubectl describe pvc`                                                                                                                                                           |
| A HTTPRoute létrejön, de nem kap forgalmat                                                                                                             | A namespace-e nem felel meg a Gateway `allowedRoutes`-ának (pl. hiányzó label) (13.6)                                                                                                           | `kubectl describe httproute <név>` → `Accepted`; `kubectl get ns --show-labels`                                                                                                                                                     |
| A Terraform első planje: `no matches for kind "NodePool"`                                                                                              | `kubernetes_manifest` egy CRD-vel, amit ugyanaz az apply telepítene (13.4)                                                                                                                      | Saját Helm chart `helm_release`-szel (vagy a CRD-t telepítő release előbb, külön applyban)                                                                                                                                          |
| `helm template`: `invalid map key` egy `{{ … }}` sornál                                                                                                | Egy YAML formázó (pl. Prettier) a `{{ }}`-t `{ { } }`-re írta át                                                                                                                                | `.prettierignore`: `**/charts/*/templates/`; a templateket a `helm lint` / `helm template` ellenőrzi, nem a szerkesztő                                                                                                              |
| A policy szimulátor `allowed`-ot mond, a valódi hívás mégis `AccessDeniedException` (pl. „Linked account doesn't have access to cost allocation tags”) | Nem IAM tiltás: a **szolgáltatás saját szabálya** (itt: egy Organization tag accountja nem kezelheti a cost allocation tageket); a szimulátor ezt nem látja (18.5)                              | A hibaüzenet szövege; a szolgáltatás dokumentációja („member account”, „management account”)                                                                                                                                        |
| Bedrock: „The provided model identifier is invalid” / „not available for this account” egy **listázott** modellre                                      | A modell a régióban létezik, de **ebben az accountban** nem hívható (18.4)                                                                                                                      | Egy próbahívás a CLI-ből (`aws bedrock-runtime converse …`) a kód előtt; egy EU / US inference profile ID (`eu.…`)                                                                                                                  |
| Bedrock: `ResourceNotFoundException: Model use case details have not been submitted`                                                                   | Az Anthropic modellekhez accountonként egyszer ki kell tölteni egy use case űrlapot; ez nem IAM (18.4)                                                                                          | Bedrock konzol → Model catalog → a modell; kb. 15 perc után él                                                                                                                                                                      |
| Egy Lambda `AccessDenied` egy `Describe…` vagy `ce:GetCostAndUsage` hívásnál                                                                           | A függvény role-jából hiányzik az action, vagy a resource-ra szűkítve van, pedig az API nem támogat resource szintű jogot (`"*"` kell)                                                          | `aws iam simulate-principal-policy --policy-source-arn <a függvény role-ja> …`; a Service Authorization Reference „Resource types” oszlopa                                                                                          |
| Az Alloy (vagy más log gyűjtő) nem fér hozzá a node `/var/log/pods` mappájához, `permission denied`, pedig root                                        | **SELinux** a node-on (Bottlerocket): egy konténer a host fájljait csak privilegizáltan olvashatja (19.2)                                                                                       | `kubectl -n monitoring logs ds/alloy`; megoldás: a logokat a Kubernetes API-n át olvasni (`pods/log` RBAC)                                                                                                                          |
| Argo CD: „namespace X is not permitted in project” / „resource … is not permitted in project”                                                          | Az **AppProject** tiltja: platform namespace, vagy egy nem engedett cluster szintű objektum; a `resource :Namespace` a `CreateNamespace` saját namespace-e, ha a whitelist üres (20.3, 21.2)    | `kubectl -n argocd describe application <app>`; `kubectl -n argocd get appproject project -o yaml`                                                                                                                                  |
| Argo CD ApplicationSet: `authentication required`                                                                                                      | A repó privát, az Argo CD-nek nincs hozzá credentialje (20.5)                                                                                                                                   | `kubectl -n argocd describe applicationset project-apps`; a repó láthatósága                                                                                                                                                        |
| Egy Application örökre „Deleting” marad, hiba és esemény nélkül                                                                                        | A finalizer neve az Argo CD 3 előtti (`resources-finalizer.argoproj.io`): az új verzió csendben figyelmen kívül hagyja (20.6, 21.3)                                                             | `kubectl -n argocd get application <app> -o jsonpath='{.metadata.finalizers}'`; az ismert nevek: a controller binárisából (20.6)                                                                                                    |
| A lebontás után az `argocd` namespace `Terminating`-ben ragad                                                                                          | Applicationök maradtak a finalizerükkel (`resources-finalizer.argocd.argoproj.io`), de az Argo CD, ami levenné, már nem fut (20.6)                                                              | `kubectl -n argocd get applications`; a lebontás előbb törölje az ApplicationSetet és az Applicationöket, amíg az Argo CD fut                                                                                                       |

### 14.2 Egy pod AWS identitásának ellenőrzése lépésről lépésre

```bash
# 1. Melyik ServiceAccountot használja a pod?
kubectl get pod <pod> -n <ns> -o jsonpath='{.spec.serviceAccountName}'; echo

# 2. Pod Identity: van association erre a ServiceAccountra?
aws eks list-pod-identity-associations --cluster-name my-cluster --namespace <ns> --service-account <sa>
#    IRSA: van annotáció a ServiceAccounton?
kubectl get sa <sa> -n <ns> -o jsonpath='{.metadata.annotations.eks\.amazonaws\.com/role-arn}'; echo

# 3. Bekerültek-e a környezeti változók a podba? (ha nem: a pod az association / annotáció ELŐTT indult → rollout restart)
kubectl exec -n <ns> <pod> -- env | grep -E 'AWS_CONTAINER_CREDENTIALS_FULL_URI|AWS_ROLE_ARN|AWS_WEB_IDENTITY_TOKEN_FILE'

# 4. Kinek látja magát a pod az AWS-ben? (ha van aws cli az image-ben, vagy egy debug konténerrel)
kubectl exec -n <ns> <pod> -- aws sts get-caller-identity
#    "assumed-role/my-cluster-my-app/…" → jó;  "assumed-role/my-cluster-node/…" → a node role-lal hív, rossz!

# 5. Szabad-e a role-nak az adott művelet? (szimuláció, a pod nélkül)
aws iam simulate-principal-policy \
  --policy-source-arn arn:aws:iam::123456789012:role/my-cluster-my-app \
  --action-names s3:PutObject \
  --resource-arns arn:aws:s3:::my-app-data/uploads/test.txt \
  --query 'EvaluationResults[].{Action:EvalActionName,Decision:EvalDecision}' --output table
```

### 14.3 Ki mit tehet a clusterben?

```bash
kubectl auth whoami                                                   # a te identitásod és groupjaid
kubectl auth can-i create deployments -n team-a                       # te
kubectl auth can-i --list -n team-a --as=system:serviceaccount:team-a:my-app   # egy ServiceAccount
kubectl get rolebindings,clusterrolebindings -A -o wide | grep <név>  # kinek van Bindingje
aws eks describe-access-entry --cluster-name my-cluster --principal-arn <arn>
aws eks list-associated-access-policies --cluster-name my-cluster --principal-arn <arn>
```

**Ha minden más csődöt mond:** a **CloudTrail** az AWS oldali hívásokat naplózza, a hívó role-jával és az elutasítás okával (`errorCode: AccessDenied`); a Kubernetes oldalt az EKS **audit log** (a control plane logok között bekapcsolható) mutatja meg.

---

## 15. Ellenőrző lista és szótár

### 15.1 Ellenőrző lista egy új EKS projekthez

**Cluster szint (egyszer):**

- [ ] Cluster IAM role (`AmazonEKSClusterPolicy`).
- [ ] `authentication_mode = "API"`, `bootstrap_cluster_creator_admin_permissions = false`.
- [ ] Admin access entryk **fix listából** (a saját role-od; a CI role csak akkor, ha a clusterbe is telepít, 10.2), `AmazonEKSClusterAdminPolicy`.
- [ ] A cluster API publikus elérése szűkítve (`public_access_cidrs`), vagy csak private endpoint.
- [ ] `eks-pod-identity-agent` addon.

**Node-ok:**

- [ ] Node role csak a node működéséhez szükséges policykkal (`AmazonEKSWorkerNodePolicy`, ECR pull, SSM); a CNI policy saját role-on.
- [ ] IMDSv2 kötelező, hop limit 1 (launch template, illetve `EC2NodeClass`).
- [ ] Karpenter / self-managed node role-ra `EC2_LINUX` access entry.

**Platform komponensek:**

- [ ] Minden AWS-t hívó addon és controller **saját** role-t kap Pod Identityvel (VPC CNI, EBS CSI, LB controller, Karpenter, ExternalDNS …).
- [ ] A controller policyk tag alapon és erőforrásra szűkítve, ahol lehet (pl. ExternalDNS csak a saját hosted zone-ra).
- [ ] A hosszú, külső forrásból származó policyk (LB controller, Karpenter) **a használt verzió hivatalos sablonjával összevetve**; a 6144 karakteres limit figyelembe véve.
- [ ] A controllerek a régiót / VPC-t a Helm értékekben kapják (hop limit 1 mellett nem érik el az IMDS-t).
- [ ] Karpenter: `iam:PassRole` csak a node role-ra; discovery tag a subneteken és a cluster SG-n; a NodePoolon `limits`.
- [ ] Default StorageClass (`gp3`, `WaitForFirstConsumer`) az EBS CSI driverhez.
- [ ] Gateway: `allowedRoutes` `Selector`-ral, nem `All`; a gateway az LB controller után jön létre (és előtte törlődik).

**Alkalmazásonként:**

- [ ] Saját ServiceAccount (`serviceAccountName` a Deploymentben).
- [ ] Ha AWS-t hív: saját role, szűk policy, Pod Identity association.
- [ ] Ha a Kubernetes API-t hívja: a lehető legszűkebb Role + RoleBinding.
- [ ] Ha egyiket sem: `automountServiceAccountToken: false`.

**Opcionális rétegek:**

- [ ] AWS szolgáltatásnak szóló role (Lambda, Scheduler): a trust policyban a **szolgáltatás** a principal; ahol a szolgáltatás más accountok nevében is dolgozik, `aws:SourceAccount` (vagy `aws:SourceArn`) feltétellel (18.2).
- [ ] A „hívó” szolgáltatás role-ja (pl. az ütemezőé) csak azt az egy célt indíthatja (`lambda:InvokeFunction` egy ARN-re).
- [ ] Bedrock: `bedrock:InvokeModel` az inference profile-ra **és** a mögötte lévő modellre (a modellre `bedrock:InferenceProfileArn` feltétellel), nem `bedrock:*`; a modell elérhetőségét egy próbahívás bizonyítja, nem a lista (18.4).
- [ ] Observability: belső elérés (port-forward), nincs nyilvános végpont; generált admin jelszó; a log gyűjtő a Kubernetes API-n át olvas, nem hostPath-szal (19).
- [ ] GitOps: saját AppProject (forrás repó, tiltott platform namespace-ek és a projekt saját operátorainak namespace-ei, nincs cluster szintű objektum); az alkalmazások projektjét a platform rögzíti, nem a git; a projekt-namespace-ek `restricted` pod security szintje is a platformtól jön, a git nem lazíthat rajta (20).
- [ ] A lebontás sorrendje: az Argo CD alkalmazásai előbb, mint a namespace-ek és maga az Argo CD (20.6).

**Emberek és CI:**

- [ ] Csapatonként access entry, a szerepnek megfelelő access policyval és scope-pal; finom jogokhoz `kubernetes_groups` + RBAC.
- [ ] CI: OIDC federation, a trust policy a konkrét repóra és branchre szűkítve, **abban a `sub` formában, amit a GitHub küld** (immutable subject, 10.2); PR-okhoz csak olvasási jogú role.
- [ ] Minden erőforrás tagelve (`Project`, `Owner`), a controllerek által létrehozottak is (4.5).

### 15.2 Szótár: Terraform

| Terraform név                                                             | Mit csinál                                                                                                                                                             |
| ------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `aws_iam_role`                                                            | IAM role; az `assume_role_policy` a trust policy (KI veheti fel)                                                                                                       |
| `data "aws_iam_policy_document"`                                          | Policy JSON előállítása HCL-ből (trust vagy permission); maga nem hoz létre semmit                                                                                     |
| `aws_iam_policy`                                                          | Customer managed policy (pl. a LB controller JSON-ja `file()`-lal)                                                                                                     |
| `aws_iam_role_policy_attachment`                                          | Egy managed policy (AWS vagy customer managed) csatolása egy role-hoz (MIT tehet)                                                                                      |
| `aws_iam_role_policy`                                                     | Inline policy a role-on                                                                                                                                                |
| `aws_iam_instance_profile`                                                | Egy EC2 példány ezen át kapja a role-t (managed node groupnál és Karpenternél nem kell kézzel)                                                                         |
| `aws_iam_openid_connect_provider`                                         | Egy OIDC issuer (token-kiadó) bemutatása az IAM-nek: az EKS clusteré (IRSA) vagy a GitHubé (CI)                                                                        |
| `aws_eks_cluster` → `access_config`                                       | `authentication_mode`, `bootstrap_cluster_creator_admin_permissions`                                                                                                   |
| `aws_eks_access_entry`                                                    | Egy IAM principal felvétele a clusterbe (`STANDARD`, `EC2_LINUX`, `EC2_WINDOWS`); opcionálisan `kubernetes_groups`                                                     |
| `aws_eks_access_policy_association`                                       | Access policy rendelése egy access entryhez, `cluster` vagy `namespace` scope-pal                                                                                      |
| `aws_eks_pod_identity_association`                                        | Pod Identity: cluster + namespace + ServiceAccount → IAM role                                                                                                          |
| `aws_eks_addon` → `pod_identity_association` / `service_account_role_arn` | IAM role adása egy addonnak (Pod Identity / IRSA)                                                                                                                      |
| `data "aws_caller_identity"`                                              | Ki futtatja a Terraformot (account ID, ARN)                                                                                                                            |
| `data "aws_eks_cluster"`                                                  | Egy létező cluster adatai név alapján (endpoint, CA, VPC, cluster SG); a platform root providerei ebből lépnek be                                                      |
| `data "aws_eks_addon_version"`                                            | Egy addon legfrissebb, a Kubernetes verzióhoz illő változata (`most_recent = true`)                                                                                    |
| `aws_ec2_tag`                                                             | Egyetlen tag egy **más által létrehozott** erőforráson (pl. az EKS cluster SG-n), az egész erőforrás átvétele nélkül                                                   |
| `aws_sqs_queue_policy`                                                    | Egy SQS sor resource-based policyja (ki küldhet bele)                                                                                                                  |
| `aws_cloudwatch_event_rule` / `_target`                                   | EventBridge szabály (milyen esemény) és cél (hova menjen, pl. SQS)                                                                                                     |
| `helm_release`                                                            | Egy Helm chart telepítése; a `chart` lehet repó, OCI cím vagy **helyi mappa** (`${path.module}/charts/…`)                                                              |
| `module "x" { count = … }`                                                | Egy egész modul ki- és bekapcsolása; hivatkozás: `module.x[0].<output>`                                                                                                |
| `kubernetes_storage_class_v1`                                             | StorageClass (a kubernetes provider 3.x-ben mindig a `_v1`-es neveket használd)                                                                                        |
| `aws_lambda_function` → `role`                                            | Egy Lambda függvény és az execution role-ja (amit a függvény futás közben felvesz)                                                                                     |
| `aws_scheduler_schedule` → `target.role_arn`                              | EventBridge Scheduler ütemezés; a role, amivel az ütemező a célt (pl. a függvényt) elindítja                                                                           |
| `aws:SourceAccount`, `aws:SourceArn` (condition kulcsok)                  | Egy service principal trust policyjában: csak ennek az accountnak / ennek az erőforrásnak a nevében veheti fel a szolgáltatás a role-t (confused deputy védelem, 18.2) |
| `aws_budgets_budget` → `subscriber_email_addresses`                       | Budget riasztás közvetlenül e-mailre: nem kell SNS topic és topic policy                                                                                               |
| `aws_ce_cost_allocation_tag`                                              | Egy tag aktiválása a költségadatokban (csak saját vagy menedzsment accountban, 16. fejezet)                                                                            |
| `random_password`                                                         | Generált jelszó a Terraformban (a state-be kerül; a kimenet `sensitive`)                                                                                               |

### 15.3 Szótár: Kubernetes objektumok és fogalmak

| Név                                                       | Mit jelent                                                                                                                                                                               |
| --------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `ServiceAccount`                                          | Egy pod identitása a clusterben; EKS-en a horgony, amihez IAM role köthető                                                                                                               |
| `Role` / `ClusterRole`                                    | MIT lehet csinálni (namespace / cluster szinten)                                                                                                                                         |
| `RoleBinding` / `ClusterRoleBinding`                      | KINEK adjuk (ServiceAccount, user, group)                                                                                                                                                |
| `system:serviceaccount:<ns>:<sa>`                         | Egy ServiceAccount teljes neve (IRSA `sub`, `--as`)                                                                                                                                      |
| `system:node:<név>`, `system:nodes`                       | A node-ok automatikus identitása (`EC2_LINUX` access entryből)                                                                                                                           |
| Node Authorizer, NodeRestriction                          | A beépített mechanizmusok, amelyek a node-ok jogait adják és a saját node-jukra szűkítik                                                                                                 |
| `automountServiceAccountToken: false`                     | Ne kerüljön token a podba, ha nem hívja a Kubernetes API-t                                                                                                                               |
| `eks.amazonaws.com/role-arn`                              | Az IRSA annotáció a ServiceAccounton                                                                                                                                                     |
| `EC2NodeClass` / `NodePool` (Karpenter)                   | **Hogyan** nézzen ki egy node AWS szinten (AMI, role, subnet, SG, IMDS, diszk) / **milyen és mennyi** node lehet (típusok, limitek, konszolidáció)                                       |
| `GatewayClass` / `Gateway` / `HTTPRoute`                  | Ki valósítja meg / a belépési pont (listenerek, `allowedRoutes`) / útvonalszabályok az app namespace-ében                                                                                |
| `EnvoyProxy` (Envoy Gateway)                              | A proxy telepítési beállításai, pl. a Service NLB annotációi                                                                                                                             |
| `StorageClass` / `PersistentVolumeClaim`                  | Milyen tárhely jöjjön létre (pl. gp3 EBS) / egy pod tárhely-kérése                                                                                                                       |
| `pods/log`, `pods/portforward`, `services/proxy`          | **Subresource**-ok: külön RBAC jog kell a pod logjának olvasásához, a port-forwardhoz, és egy Service API serveren át történő eléréséhez (19.3)                                          |
| `Application` / `ApplicationSet` / `AppProject` (Argo CD) | Egy telepítendő egység (honnan, hova) / Application-ök gyártása egy generátorból (pl. a repó mappáiból) / mit telepíthet egy Application (forrás, cél namespace-ek, objektumfajták) (20) |
| Finalizer                                                 | Egy objektumon lévő jelző: a törlés addig vár, amíg egy controller elvégzi a takarítást és leveszi; ha a controller már nem fut, az objektum beragad                                     |

### 15.4 Szótár: CLI

| Parancs                                                                                             | Mire jó                                                                                                                                        |
| --------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------- |
| `aws sts get-caller-identity`                                                                       | Ki vagyok az AWS-ben?                                                                                                                          |
| `aws eks update-kubeconfig --name <c>`                                                              | A kubeconfig beállítása (exec: `aws eks get-token`)                                                                                            |
| `aws eks list-access-entries` / `describe-access-entry`                                             | Kik léphetnek be a clusterbe                                                                                                                   |
| `aws eks list-associated-access-policies`                                                           | Mit tehet egy access entry                                                                                                                     |
| `aws eks list-access-policies`                                                                      | Milyen access policyk léteznek                                                                                                                 |
| `aws eks list-pod-identity-associations`                                                            | Melyik ServiceAccount melyik role-t kapja                                                                                                      |
| `aws iam simulate-principal-policy`                                                                 | Szabad-e egy role-nak egy művelet (szimuláció)                                                                                                 |
| `kubectl auth whoami`                                                                               | Ki vagyok a Kubernetesben?                                                                                                                     |
| `kubectl auth can-i <verb> <resource> [--as=…] [--list]`                                            | Mit tehet egy identitás                                                                                                                        |
| `aws eks describe-cluster-versions`                                                                 | Mely Kubernetes verziók vannak standard supportban                                                                                             |
| `aws eks describe-addon-versions` / `describe-addon-configuration --query podIdentityConfiguration` | Egy addon verziói / milyen ServiceAccountot használ és milyen policyt ajánl hozzá az AWS                                                       |
| `aws iam list-open-id-connect-providers`                                                            | Van-e már (pl. GitHub) OIDC provider az accountban (accountonként egy)                                                                         |
| `helm show values / crds <chart> --version <v>`                                                     | Egy chart beállítható értékei / CRD sémái (cluster nélkül)                                                                                     |
| `helm lint` / `helm template`                                                                       | Egy chart ellenőrzése / a végleges YAML legenerálása cluster nélkül                                                                            |
| `terraform console`                                                                                 | Kifejezések, `local` értékek kipróbálása (pl. `keys(local.x)`, `cidrsubnet(...)`)                                                              |
| `gh api repos/<owner>/<repo>/actions/oidc/customization/sub`                                        | Milyen `sub` formát küld a repó a tokenjeiben (immutable subject?)                                                                             |
| `aws resourcegroupstaggingapi get-resources --tag-filters Key=…,Values=…`                           | Minden erőforrás egy taggel, szolgáltatásokon át; **percekig még a törölteket is listázza**                                                    |
| `kubectl get --raw /api/v1/namespaces/<ns>/services/<svc>:<port>/proxy/<path>`                      | Egy clusteren belüli Service elérése az API serveren át, port-forward nélkül (a `services/proxy` RBAC jogod kell hozzá)                        |
| `aws bedrock list-foundation-models` vs. `aws bedrock-runtime converse --model-id <id>`             | Mi létezik a régióban / mi hívható ténylegesen ebben az accountban (a kettő eltérhet, 18.4)                                                    |
| `aws cloudtrail lookup-events --lookup-attributes AttributeKey=EventName,AttributeValue=<API>`      | Ki, mikor, milyen paraméterekkel hívta (pl. milyen tagekkel jött létre egy kötet), akkor is, ha az erőforrás már nincs meg; 5–15 perc késéssel |

### 15.5 Az egész egy bekezdésben

Egy EKS clusterben két világ van: az **AWS**, ahol az **IAM** dönt, és a **Kubernetes**, ahol az **RBAC** (EKS-en az access policykkal kiegészítve). A kettő nem ismeri egymás identitásait, ezért hidak kellenek. **Emberek és CI** az **access entry**-n át jutnak be a clusterbe, és ott access policyval vagy RBAC-kal kapnak jogot; a CI ráadásul **OIDC federation**-nel kap AWS identitást, kulcs nélkül. A **node-ok** a node IAM role-lal hívják az AWS-t, és egy **`EC2_LINUX` access entry**-vel automatikus Kubernetes identitást kapnak (`system:nodes`), amihez nem kell RBAC. A **podok** a Kubernetes API-hoz **ServiceAccount + RBAC**-kal, az AWS-hez **Pod Identity**-vel (vagy IRSA-val) jutnak hozzá, mindig **saját, szűk** role-lal, és soha nem a node role-lal. A clusterenként egyszeri dolgok (OIDC provider vagy Pod Identity agent, a node role-ok, az admin lista) után **minden új alkalmazás csak egy ServiceAccountot, egy role-t és egy associationt** kap, és onnantól minden replikája, minden node-on, automatikusan megkapja a jogait.

---

## 16. Megosztott AWS account: mi közös, és hogyan különíted el a sajátodat

Egy tanuló, csapat- vagy céges sandbox accountban többen dolgoznak, és az account gyakran egy **AWS Organization** tagja, amit egy másik account kezel. Ha más régióban dolgozol, mint a többiek, a regionális erőforrások (VPC, EKS, EC2) nem keverednek, de **sok minden akkor is közös**:

| Közös                                       | Miért számít                                                                              | Mit tehetsz                                                                                                                                                                     |
| ------------------------------------------- | ----------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **IAM** (role-ok, policyk, OIDC providerek) | Az IAM **globális**: egy névütközés elhasaló apply; egy rossz trust policy másokra is hat | Minden név a projekt nevével kezdődjön; egy role-t csak a saját projekted kódja kezeljen                                                                                        |
| **A GitHub OIDC provider**                  | Accountonként **egy** lehet `token.actions.githubusercontent.com`-ra (10.2)               | Ha már létezik, megkeresed (`data`), nem hozod létre; a `destroy` így nem törli másokét                                                                                         |
| **S3 bucket nevek**                         | **Minden** account között globálisak                                                      | Account ID és régió a névben: `<projekt>-tfstate-<account>-<régió>`                                                                                                             |
| **Kvóták** (pl. 5 Elastic IP régiónként)    | Accountonként és régiónként közösek                                                       | Egy saját régió a legegyszerűbb; az apply előtt ellenőrizd a szabad mennyiséget                                                                                                 |
| **SCP** (Service Control Policy, 4.3)       | A szervezet tilthat actionöket vagy régiókat: ilyenkor egy admin is `AccessDenied`-et kap | Előre: `aws iam simulate-principal-policy` (14.2) a szükséges actionökre. Amit a szimulátor **nem** lát: a szolgáltatások saját, Organization-szintű szabályait (lent, és 18.5) |
| **A számla**                                | Egy számla mindenkinek                                                                    | Tagek (lent); egy account szintű budget mindenkit figyelne, ezért tag alapú költségfigyelés kell                                                                                |

**A tagek itt kapnak igazi szerepet.** Egy közös accountban a „mi az enyém?” kérdésre a név nem elég (két ember választhatja ugyanazt a projektnevet). Ezért két tag kerül mindenre: `Project` (melyik környezet) és `Owner` (kié; egy rövid azonosító, nem e-mail cím, mert a tagek sok helyen látszanak). Ezek **nem jogosultságok**: senkit nem akadályoznak meg semmiben. Arra valók, hogy

- egy lebontás utáni ellenőrzés **csak a te** maradékaidat keresse (`Project` **és** `Owner` szerint), ne listázza mások erőforrásait;
- a költség később tag szerint szűrhető legyen. Ehhez a tageket a _Billing → Cost allocation tags_ oldalon **aktiválni** kell; Organizationben ezt általában csak a **menedzsment account** teheti meg, és csak az aktiválás utáni költségekre érvényes. Addig a legjobb közelítés a **régióra** szűrés, ha a régiót csak te használod.
  _A projektben kiderült:_ egy tag accountban már a tagek listázása is elutasított (`Linked account doesn't have access to cost allocation tags`), pedig a policy szimulátor `allowed`-ot mondott. A régiós szűrés pedig tényleg csak közelítés: a költségfigyelő teszt másnapján egy fillérnyi `AWS Payment Cryptography` tétel jelent meg a „saját” régióban, amit a projekt soha nem használt, vagyis valaki más is dolgozik ott.

A tagek a controllerek erőforrásaira nem jutnak el maguktól (4.5): ezt is be kell állítani, különben pont a drága, futás közben létrejövő dolgok (node-ok, load balancerek, kötetek) maradnak jelöletlenül.

**A tag alapú policy szűkítés (4.5) és a te tagjeid nem keverendők össze:** a controllerek a **saját** tagjeikkel (pl. `elbv2.k8s.aws/cluster`) kapnak jogot a saját erőforrásaikra. Ha egy közös accountban valaki tag alapú IAM szabályt akar a projektekre (pl. „csak a `Project=x` tagű EC2-t állíthatod le”), az már valódi jogosultság: akkor a tag **létrehozását és módosítását** is szabályozni kell (`aws:RequestTag`, `aws:TagKeys`), különben bárki ráírhatná a saját tagjét egy idegen erőforrásra.

**Ellenőrzés egy megosztott accountban, mielőtt bármit létrehozol** (csak olvas):

```bash
aws sts get-caller-identity                              # ki vagy, melyik accountban
aws organizations describe-organization                  # tagja-e egy Organizationnek (ha a jogod engedi)
aws iam list-open-id-connect-providers                   # van-e már GitHub OIDC provider
aws ec2 describe-vpcs --region <régió> --query 'Vpcs[].[VpcId,IsDefault]'   # dolgozik-e már valaki a régióban
aws eks list-clusters --region <régió>
aws iam simulate-principal-policy --policy-source-arn <a te ARN-ed> \
  --action-names eks:CreateCluster ec2:CreateNatGateway iam:CreateRole iam:PassRole \
  --query 'EvaluationResults[].{Action:EvalActionName,Decision:EvalDecision}' --output table
```

---

## 17. Az első éles futás tanulságai jogosultsági szemmel

Az eks-platform-template első teljes futása (felépítés, CI, smoke teszt, lebontás) négy hibát hozott elő. Mindegyik a 2. fejezet valamelyik „kapujánál” akadt el, és mindegyikből általános tanulság lett.

### 17.1 A CI nem tudta felvenni a role-ját (authentication, AWS)

|                 |                                                                                                                                                                             |
| --------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Tünet**       | `Could not assume role with OIDC: Not authorized to perform sts:AssumeRoleWithWebIdentity`, 12 próbálkozás után feladja                                                     |
| **Melyik kapu** | Authentication az STS-nél: a token hiteles volt, de a trust policy feltétele nem teljesült                                                                                  |
| **Ellenőrzés**  | a role trust policyja (`aws iam get-role`), a provider audience-e (`aws iam get-open-id-connect-provider`), a repó `sub` formája (`gh api …/oidc/customization/sub`)        |
| **Ok**          | A repón be volt kapcsolva az **immutable subject** (10.2): a token `sub`-ja `repo:<owner>@<id>/<repo>@<id>:pull_request` volt, a trust policy a csak név alapú formát várta |
| **Javítás**     | a trust policy azt a prefixet kapja, amit a GitHub ténylegesen küld (`github_oidc_subject_prefix`), és egy ellenőrzés az apply előtt összeveti a kettőt                     |

**Tanulság:** egy feltétel értékét, amit **a túloldal** határoz meg (itt a GitHub tokenjének formája), a forrásból ellenőrizd, ne feltételezd. A hibaüzenet ilyenkor nem mondja meg, melyik feltétel nem teljesült: a trust policyt és a tényleges tokent kell egymás mellé tenni.

### 17.2 Egy PVC `Pending` maradt (nem jogosultsági hiba, de annak látszhatott)

|                   |                                                                                                                                                              |
| ----------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| **Tünet**         | a smoke teszt tárolási próbája időtúllépéssel elbukott; `kubectl describe pvc`: `no persistent volumes available for this claim and no storage class is set` |
| **Az első gyanú** | az EBS CSI driver role-ja (14.1: „PVC `Pending` → nincs role”)                                                                                               |
| **Ok**            | nem volt **default** StorageClass: a tervben szerepelt, a fájl létezett, de üresen; az újabb EKS a `gp2`-t már nem jelöli defaultnak (9.6)                   |
| **Javítás**       | a `gp3` StorageClass a default annotációval, az `ebs.csi.aws.com` provisionerrel                                                                             |

**Tanulság:** ugyanaz a tünet (PVC `Pending`) több okra is utalhat. Az esemény szövege (`no storage class is set`) eldönti: jogosultsági hiba esetén a PVC-hez tartozó StorageClass megvan, és az `ebs-csi-controller` logjában `AccessDenied` látszik. A dokumentáció és a valóság el is térhet: csak egy futás bizonyítja, hogy a kód azt csinálja, amit leírtunk.

### 17.3 A VPC törlése a load balancer security groupjaira várt (sorrend a lebontásban)

|                |                                                                                                                                                                                                               |
| -------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Tünet**      | a `destroy` a VPC-nél ~12 percig „Still destroying”                                                                                                                                                           |
| **Ellenőrzés** | `aws ec2 describe-security-groups --filters Name=vpc-id,Values=<vpc>`: két `k8s-…` security group maradt, mindkettő az LB controlleré (`elbv2.k8s.aws/cluster` taggel)                                        |
| **Ok**         | az LB controller az NLB után, **kicsit később** törli a security groupjait (amikor az NLB hálózati interfészei felszabadulnak). A lebontás közben magát a controllert is törölte, mielőtt ez megtörtént volna |
| **Javítás**    | a lebontás a Gatewayt a controller **működése közben** törli, és megvárja, hogy a load balancer **és** a security groupok eltűnjenek; ami mégis marad, azt a tag alapján (csak a saját clusterét) törli       |

**Tanulság:** a 13.5 `depends_on` szabálya („a gateway előbb törlődjön, mint az LB controller”) szükséges, de nem elég. A controller **aszinkron** takarít: nem a parancs lefutására kell várni, hanem az **eredményre** (eltűnt-e minden, amit létrehozott). Ugyanez a minta, mint a Karpenter node-jainál (13.4).

### 17.4 A system node-okon nem volt `Project` / `Owner` tag

|             |                                                                                                                                                                  |
| ----------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Tünet**   | a tag szerinti lekérdezés nem listázott EC2 példányt és kötetet                                                                                                  |
| **Ok**      | a launch template megkapta a `default_tags`-t, de a node group által **belőle indított** példányok és kötetek csak a `tag_specifications` tartalmát kapják (4.5) |
| **Javítás** | `tag_specifications` az `instance` és a `volume` típusra; a lebontás utáni ellenőrzés emellett az EKS saját `eks:cluster-name` tagjére is keres                  |

**Tanulság:** a tagek nem jogosultságok, de a **lebontás ellenőrzése** rájuk épül. Ami jelöletlen, az egy közös accountban (16. fejezet) „láthatatlan” marad. A törlést egyébként nem veszélyeztette: azt a Terraform a state alapján végzi, és a node group törlésével a példányok is megszűnnek.

### 17.5 A CloudTrail mint bizonyíték

Egy tag vagy egy jog meglétét sokszor csak **utólag** lehet ellenőrizni: a smoke teszt kötetét a teszt végén törölte, a Karpenter node-ját a Karpenter leállította. Ilyenkor a **CloudTrail** megmutatja, milyen paraméterekkel jött létre:

```bash
# milyen tagekkel hozta létre az EBS CSI driver a kötetet (5-15 perc késéssel jelenik meg)
aws cloudtrail lookup-events --region <régió> \
  --lookup-attributes AttributeKey=EventName,AttributeValue=CreateVolume \
  --start-time "$(date -u -d '-30 min' +%FT%TZ)" --query 'Events[].CloudTrailEvent' --output text \
  | jq -r '"\(.responseElements.volumeId // "-"): " + ([.requestParameters.tagSpecificationSet.items[]?.tags[]? | "\(.key)=\(.value)"] | join(", "))'

# egy leállított EC2 példány tagjei: kb. egy óráig még "terminated" állapotban látszik
aws ec2 describe-instances --region <régió> --filters Name=tag:karpenter.sh/nodepool,Values='*' \
  --query 'Reservations[].Instances[].[InstanceId, State.Name, join(`,`, Tags[?Key==`Owner`].Value)]'
```

Ugyanez a CloudTrail mutatja meg egy `AccessDenied` hívóját és okát is (14.3): a jogosultsági hibakeresés és az „mi történt valójában” kérdés ugyanazzal az eszközzel válaszolható meg.

---

## 18. AWS szolgáltatások egymás között: service role-ok és a confused deputy

Eddig a „ki” mindig egy ember, egy CI, egy node vagy egy pod volt. Van egy negyedik fajta is: **egy AWS szolgáltatás, ami a te nevedben dolgozik.** Egy Lambda függvény a te role-oddal hívja az EC2-t, egy ütemező a te role-oddal indítja a függvényt. A template költségfigyelője (`terraform/account/`) pont ilyen: egy óránkénti maradék-ellenőrző és egy heti AI költségösszegző Lambda, egy-egy EventBridge Scheduler ütemezéssel.

```mermaid
flowchart LR
    SCH["EventBridge Scheduler<br/>(scheduler.amazonaws.com)"] -- "felveszi: ütemező role<br/>lambda:InvokeFunction EGY függvényre" --> FN["Lambda függvény"]
    FN -- "felveszi: függvény role<br/>Describe…, ce:GetCostAndUsage, bedrock:InvokeModel" --> AWS["AWS API-k"]
    FN -- "sns:Publish a saját topicra" --> SNS["SNS topic"] --> MAIL["e-mail"]
    BUD["AWS Budgets / Cost Anomaly Detection"] -- "saját e-mail feliratkozó<br/>(nincs role, nincs topic)" --> MAIL
```

### 18.1 Két identitás, két role

| Identitás                       | A trust policy principalja                        | Mit tehet                                                                                                                                                        | Miért külön                                                                             |
| ------------------------------- | ------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------- |
| **A függvény** (execution role) | `lambda.amazonaws.com`                            | amit a kódja hív: `ec2:Describe…`, `eks:DescribeCluster`, `ce:GetCostAndUsage`, `bedrock:InvokeModel`, `sns:Publish` a saját topicra, a saját log groupjába írás | ez a „munkás”: a kód futás közben ezzel a role-lal dolgozik                             |
| **Az ütemező**                  | `scheduler.amazonaws.com` (+ `aws:SourceAccount`) | **csak** `lambda:InvokeFunction` erre az egy függvényre                                                                                                          | ha az ütemező a függvény role-ját kapná, az ütemező is mindent tehetne, amit a függvény |

Ez a 12.2 ökölszabálya, AWS szolgáltatásokra: **a role az identitáshoz tartozik**. A sablon (`modules/scheduled-lambda`) minden függvényhez mindkét role-t létrehozza:

```hcl
# Az ütemező role-ja: csak ezt az egy függvényt indíthatja
data "aws_iam_policy_document" "scheduler_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["scheduler.amazonaws.com"]
    }
    condition {                       # 18.2: csak EBBEN az accountban lévő ütemezések nevében
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

data "aws_iam_policy_document" "invoke" {
  statement {
    actions   = ["lambda:InvokeFunction"]
    resources = [aws_lambda_function.this.arn] # ez az egy függvény, semmi más
  }
}
```

### 18.2 A confused deputy („megtévesztett helyettes”)

Egy **service principal** (`scheduler.amazonaws.com`) nem egy konkrét gép vagy program, hanem **maga a szolgáltatás**, ami **minden AWS ügyfélnek** dolgozik. Ha a trust policy csak annyit mond, hogy „a Scheduler szolgáltatás felveheti ezt a role-t”, akkor elvben a Scheduler **bárki** nevében felvehetné, aki valahogy rá tudja venni, hogy a te role-oddal dolgozzon. Ez a klasszikus **confused deputy** helyzet: a „helyettes” (a szolgáltatás) jogosan fér hozzá valamihez, de egy idegen kérésére használja ezt a jogot.

A védelem egy feltétel a trust policyban, ami megmondja, **kinek a nevében** dolgozhat a szolgáltatás:

| Condition kulcs     | Jelentése                                                                                       | Mikor                                          |
| ------------------- | ----------------------------------------------------------------------------------------------- | ---------------------------------------------- |
| `aws:SourceAccount` | csak akkor, ha a kérés ebből az accountból indul (pl. egy itteni ütemezés)                      | a legegyszerűbb, a template ezt használja      |
| `aws:SourceArn`     | csak akkor, ha egy **konkrét** erőforrás nevében (pl. egy adott ütemezés vagy SNS topic ARN-je) | szigorúbb; ha az erőforrás ARN-je előre ismert |

Az AWS dokumentációja minden olyan szolgáltatásnál ajánlja, ami más accountok nevében is dolgozik (Scheduler, SNS, S3 értesítések, CloudTrail…). **A Lambda execution role** trust policyján a template nem tesz ilyen feltételt: egy függvényhez role-t csak az rendelhet, akinek `iam:PassRole` joga van rá (4.6), és ez egy másik accountból nem lehetséges. A két védelem együtt: **PassRole** (ki adhatja tovább a role-t) és **SourceAccount / SourceArn** (kinek a nevében veheti fel a szolgáltatás).

### 18.3 Identity-based vagy resource-based: ki engedi az SNS-t és az e-mailt?

| Ki küld                             | Hova              | Mi engedi                                                                                                         | Miért így                                                                                                                                                                                                        |
| ----------------------------------- | ----------------- | ----------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| A Lambda függvény                   | a saját SNS topic | **identity-based**: `sns:Publish` a függvény role-ján, a topic ARN-jére                                           | ugyanabban az accountban az identity policy elég, topic policy nem kell (4.4)                                                                                                                                    |
| AWS Budgets, Cost Anomaly Detection | e-mail            | **semmilyen role**: a saját e-mail feliratkozójuk (`subscriber_email_addresses`, `subscriber { type = "EMAIL" }`) | ha SNS-be küldenének, a topicnak **resource-based** policy kellene, ami a `budgets.amazonaws.com` / `costalerts.amazonaws.com` szolgáltatásnak engedi a publikálást, és erre is kellene confused deputy feltétel |

**A tanulság:** egy szolgáltatás egy másik szolgáltatás **erőforrásába** írhat a saját role-ja nélkül is, de akkor az **erőforrás** policyja dönt (resource-based). Ha van egyszerűbb csatorna (itt a beépített e-mail), az kevesebb jogosultságot és kevesebb hibalehetőséget jelent.

**Resource szintű jog, ahol lehet, `"*"`, ahol nem lehet:** a `Describe…` hívások és a `ce:GetCostAndUsage` nem támogatnak resource szintű szűkítést, ott `"*"` a helyes (csak olvasnak). Az `eks:DescribeCluster` igen: ott a cluster ARN-re szűkít a policy. Hogy egy action mit támogat, a **Service Authorization Reference** („Actions, resources, and condition keys for …”) „Resource types” oszlopa mutatja.

### 18.4 Bedrock: az inference profile és a „listed ≠ callable”

Az AI összegző egy **inference profile**-on át hívja a modellt (`eu.anthropic.claude-haiku-4-5-…`). A profile egy „útválasztó”: a kérést a földrajzi régió (EU) **bármelyik** régiójába küldheti, ahol a modell fut. Ezért a jog **két** ARN-re kell:

```hcl
statement {                         # 1. a profile
  actions   = ["bedrock:InvokeModel"] # a Converse API is InvokeModel-ként engedélyeződik
  resources = ["arn:aws:bedrock:<régió>:<account>:inference-profile/eu.anthropic.claude-haiku-4-5-20251001-v1:0"]
}
statement {                         # 2. a modell, bármelyik régióban, de CSAK a profile-on át
  actions   = ["bedrock:InvokeModel"]
  resources = ["arn:aws:bedrock:*::foundation-model/anthropic.claude-haiku-4-5-20251001-v1:0"]
  condition {
    test     = "StringEquals"
    variable = "bedrock:InferenceProfileArn" # a Bedrock tölti ki, ha a hívás profile-on át jött
    values   = ["arn:aws:bedrock:<régió>:<account>:inference-profile/eu.anthropic.claude-haiku-4-5-20251001-v1:0"]
  }
}
```

Csak az egyik ARN kevés: a profile nélkül a hívás el sem indul, a modell nélkül a profile nem tudja továbbítani. A **feltétel** a második ARN-en azt zárja ki, hogy a role a modellt közvetlenül, a profile megkerülésével hívja: a jog csak arra az útra szól, amit a kód tényleg használ. (Ezt a formát a második projekt workere élesben használta; a template összegzője utána kapta meg.) A `bedrock:*` a `"*"`-ra működne, de minden modellt és minden Bedrock műveletet engedne.

**Három kapu, amiből csak egy az IAM:**

| Kapu                            | Mit dönt el                                                                   | Mit láttunk a projektben                                                                                                                  |
| ------------------------------- | ----------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------- |
| **IAM**                         | szabad-e a role-nak az `InvokeModel` erre az ARN-re                           | rendben volt                                                                                                                              |
| **Elérhetőség az accountban**   | a régió modellkatalógusában szereplő modell **ebben az accountban** hívható-e | a legújabb modellek **szerepeltek a listában**, mégis „not available for this account” volt a válasz: egy próbahívás döntött, nem a lista |
| **Az Anthropic use case űrlap** | kitöltötte-e valaki az accountban (egyszeri, accountonkénti, ingyenes)        | egy reggeli CLI próbahívás még működött, a Lambda órákkal később `Model use case details have not been submitted`-et kapott               |

**A tervezés, ami ezt kibírta:** a számokat a Cost Explorer adja, a modell csak a szöveget. Amikor a modell elérhetetlen volt, a levél a valódi táblázattal és a hibaüzenettel ment ki: egy jogosultsági (vagy elérhetőségi) hiba csak a „kényelmi” részt vitte el, a lényeget nem.

### 18.5 Mit lát a policy szimulátor, és mit nem

Az `aws iam simulate-principal-policy` (14.2) azt mondja meg, hogy **az IAM policyk** (identity, permission boundary, és ahol a szimulátor kiértékeli, az Organization policyk) alapján szabad-e egy action. Amit **nem** lát:

- **a szolgáltatások saját szabályait:** egy Organization tag accountja nem kezelheti a cost allocation tageket (16. fejezet). A szimulátor `allowed`-ot mondott, a valódi hívás `AccessDeniedException`-t adott;
- **az elérhetőséget és az előfeltételeket:** egy modell hívhatóságát, a use case űrlapot, egy kvótát;
- **a resource-based policykat** (ha nem adod meg őket külön a szimulátornak), például egy S3 bucket vagy egy KMS kulcs policyját.

**Gyakorlat:** a szimulátor a gyors, olcsó első szűrő; a végső bizonyíték egy **valódi, olvasó hívás** a kód megírása előtt (`aws ce list-cost-allocation-tags`, `aws bedrock-runtime converse …`). Az `AccessDenied` **szövege** megmondja, melyik kapu volt: „is not authorized to perform” → IAM; „Linked account doesn't have access”, „not available for this account”, „use case details” → a szolgáltatás saját kapuja.

---

## 19. Observability jogosultsági szemmel

> **Élesben ellenőrizve** (éles teszt 2, 2026-12-17): a Prometheus 27 targetet gyűjt, a Loki megkapja a logokat, a Grafana a generált jelszóval nyílik. A 19.1 két parancsa: a kube-state-metrics minden Secretet listázhat (`yes`, a várt eredmény), az Alloy a podokra és a `pods/log`-ra csak `get`, `list`, `watch` jogot kapott.

Az observability stack (Prometheus, Grafana, Loki, Alloy a `monitoring` namespace-ben) **egyetlen AWS hívást sem** végez: helyben, gp3 köteteken tárol. A jogosultsági kérdések itt mind a **Kubernetes** oldalon vannak, és egy harmadik szinten, **a node operációs rendszerén**.

### 19.1 Ki mit olvas

| Komponens               | Kubernetes jog (a chart ClusterRole-ja)                                                       | Miért kell                                                               |
| ----------------------- | --------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------ |
| **Prometheus**          | podok, Service-ek, endpointok, node-ok listázása és figyelése; a node-ok `/metrics` végpontja | ebből tudja, **kit** kell lekérdezni (service discovery)                 |
| **Prometheus operator** | a saját objektumai (`Prometheus`, `ServiceMonitor`, …), StatefulSetek, Secretek, ConfigMapek  | a Prometheus podokat ő hozza létre, a konfigurációjukat Secretbe írja    |
| **kube-state-metrics**  | szinte minden objektumfajta **listázása**, Secreteké is                                       | a cluster állapotából metrikákat gyárt (hány pod fut, milyen állapotban) |
| **node-exporter**       | semmi a Kubernetes API felé                                                                   | a node saját adatait olvassa (CPU, memória, diszk), DaemonSetként        |
| **Alloy**               | podok listázása, **`pods/log`** olvasása                                                      | a podok logjait az API-n át olvassa (19.2)                               |
| **Grafana**             | a dashboard-sidecarja ConfigMapeket (és Secreteket) olvas, címke alapján                      | a dashboardokat ConfigMapekből tölti be                                  |
| **Loki**                | nincs                                                                                         | csak fogadja és tárolja a logokat                                        |

**Széles olvasás, és ez rendben van?** Egy monitoring rendszernek mindent **látnia** kell, de **módosítania** semmit. A kockázat a **Secretek** listázása: a `list` jog a Secretek **tartalmát** is visszaadja, nem csak a nevüket. A kube-state-metrics csak metaadatot exportál belőlük, de ha valaki átveszi a podját, a ServiceAccountjával minden Secretet olvashat. Szigorúbb clusterben a kube-state-metrics `secrets` gyűjtője kikapcsolható (`collectors` lista a chartban). Ellenőrzés az éles clusterben:

```bash
kubectl auth can-i list secrets -A --as=system:serviceaccount:monitoring:kube-prometheus-stack-kube-state-metrics
kubectl auth can-i --list --as=system:serviceaccount:monitoring:alloy | grep -E 'pods|log'
```

EKS-en a `--list` figyelmeztet („webhook authorizer does not support user rule resolution”): az access entryk egy webhook authorizeren át működnek, amit a `--list` nem tud felsorolni. Az RBAC-ből adott jogok (mint itt) így is látszanak.

### 19.2 A harmadik kapu: SELinux a node-on

A legtöbb leírás a log gyűjtőt (Promtail, Fluent Bit, Alloy) **hostPath**-szal telepíti: a konténer a node `/var/log/pods` mappáját olvassa. Bottlerocketen ez nem megy: a node-on **SELinux** fut, ami a konténereket egy külön címkével (`container_t`) futtatja, és nem engedi nekik a host fájljait, **akkor sem, ha a konténerben root a felhasználó**.

| Szint                         | Mi dönt                                                 | Példa                                                       |
| ----------------------------- | ------------------------------------------------------- | ----------------------------------------------------------- |
| AWS                           | IAM                                                     | szabad-e a podnak S3-ba írni                                |
| Kubernetes                    | RBAC (+ admission)                                      | szabad-e a podnak a logokat olvasni az API-n át             |
| **Node (operációs rendszer)** | **SELinux** (mandatory access control) és a Linux jogok | szabad-e a konténer folyamatának a host egy fájlját olvasni |

A megkerülés (privilegizált konténer) pont azt a védelmet kapcsolná ki, amiért a Bottlerocketet választottuk. **A template megoldása:** az Alloy a logokat a **Kubernetes API-n át** olvassa (`loki.source.kubernetes`), ahogy a `kubectl logs` is. Ehhez egy szűk RBAC jog elég (`pods/log` `get`), hostPath nem kell, és a jogosultság ott van, ahol látszik és ellenőrizhető: a ClusterRole-ban. Az ára: több forgalom az API server felé, ami egy kis clusternél nem számít.

### 19.3 Port-forward és az API server proxy: a te RBAC jogaiddal

A Grafana és a Prometheus nem kap nyilvános címet (nincs HTTPRoute, a Service `ClusterIP`). Két módon érhetők el, és mindkettő **a te Kubernetes jogaidon** megy át:

| Mód                                                                            | Mire                             | Milyen RBAC jog kell                                  | Hol használja a template           |
| ------------------------------------------------------------------------------ | -------------------------------- | ----------------------------------------------------- | ---------------------------------- |
| `kubectl port-forward svc/<svc> 3000:80`                                       | egy böngészőnek (Grafana UI)     | `pods/portforward` `create` (a Service mögötti podra) | README, a Grafana és az Argo CD UI |
| `kubectl get --raw /api/v1/namespaces/<ns>/services/<svc>:<port>/proxy/<path>` | egy-egy HTTP kérés egy scriptből | `services/proxy` `get`                                | a smoke test 7. és 8. tesztje      |

Ezek **subresource**-ok: a `pods` olvasása nem jelenti a `pods/portforward` jogát. Egy `view` jogú auditor lát mindent, de nem tud port-forwardolni, és így a belső UI-kat sem éri el. A nyilvános végpont helyett ez a védelem: **aki eléri a Grafanát, annak már cluster joga van**, és a Grafana saját jelszava csak a második réteg.

**A Grafana admin jelszava:** a chart alapértelmezése (`prom-operator`) minden leírásban benne van, ezért a template a Terraformban generál egyet (`random_password`), Secretbe teszi, és a chart onnan olvassa (`admin.existingSecret`). A jelszó a Terraform state-be is bekerül; ezért `sensitive` az output (különben az apply kiírná), és ezért titkos a state bucket.

---

## 20. GitOps: delegált jogosultság

> **Élesben ellenőrizve** (éles teszt 2, 2026-12-17), két javítással: az AppProject-nek engednie kell a `Namespace` objektumot, és ezt egy ValidatingAdmissionPolicy egészíti ki (20.3, 20.7); a törlési finalizer neve az Argo CD 3-ban megváltozott (20.6). Mindkettőt csak egy éles futás tudta megmutatni (21).

### 20.1 Ki telepít, és kinek a jogával?

GitOps nélkül az telepít, akinek **cluster joga** van: te `kubectl`-lel, vagy a CI egy access entryvel (10.2). GitOps-szal **egy program telepít a clusteren belülről**, a saját ServiceAccountjával, és azt, hogy **mit**, a git tartalma dönti el:

```mermaid
flowchart LR
    DEV["fejlesztő / CI"] -- "git push<br/>(GitHub jogosultság)" --> GIT["git repó<br/>k8s/apps/"]
    ARGO["Argo CD<br/>(a clusterben)"] -- "olvassa (pull)" --> GIT
    ARGO -- "telepít: a SAJÁT ServiceAccountjával<br/>(cluster admin közeli RBAC)" --> K8S["Kubernetes API"]
    PROJ["AppProject 'project'"] -. "korlátozza, mit telepíthet egy Application" .-> ARGO
```

Ennek két következménye van:

- **A CI-nak nem kell cluster jog** (pull modell). Az alkalmazás CI-ja csak ECR-be pushol és a gitbe ír (11.3: „nem kell, ha GitOps telepít”). Egy kiszivárgott CI credential nem nyit utat a clusterbe.
- **A git írási joga lesz a cluster hozzáférés.** Aki a figyelt mappába commitolhat, az telepíthet, az Argo CD jogával. A cluster védelme így részben **a GitHubra kerül át**: branch protection, kötelező review, ki írhat a repóba. Ezért a figyelt branch (`gitops.revision`) mindig egy **védett** branch legyen.

**Ez a delegált jogosultság:** egy széles jogú program (a „helyettes”) a te nevedben dolgozik. Ugyanaz a gondolat, mint a 18.2 confused deputy kérdése: nem elég, hogy a helyettesnek joga van, azt is szabályozni kell, **kinek a kérésére** és **mire** használhatja.

### 20.2 Két jogosultsági réteg egymás fölött

| Réteg                                    | Ki dönt                                      | Mit enged az Argo CD-nek                                                                                               |
| ---------------------------------------- | -------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------- |
| **Kubernetes RBAC**                      | a chart ClusterRole-ja                       | az application-controller gyakorlatilag **mindent, mindenhol** (bármilyen objektumot telepíthet, módosíthat, törölhet) |
| **AppProject** (az Argo CD saját rétege) | a platform (Terraform, `charts/gitops-apps`) | egy adott Application **ebből** a forrásból, **ezekbe** a namespace-ekbe, **ezeket** az objektumfajtákat telepítheti   |

Az RBAC azt mondja meg, mit **tud** az Argo CD; az AppProject azt, mit **tesz meg** egy alkalmazás kérésére. Az AppProject-et az Argo CD maga érvényesíti, a Kubernetes nem tud róla: ha valaki az Argo CD-t megkerülve, közvetlenül a ServiceAccountjával dolgozna, az AppProject nem védene. Ezért a két réteg együtt ér valamit, és ezért nem kap senki más hozzáférést az `argocd` namespace-hez.

### 20.3 A template AppProject-je

```yaml
spec:
  sourceRepos: [ "https://github.com/<owner>/<repo>.git" ]   # csak a projekt repója
  destinations:
    - { server: https://kubernetes.default.svc, namespace: "*" }            # bármelyik namespace…
    - { server: https://kubernetes.default.svc, namespace: "!kube-system" } # …KIVÉVE a platformé
    - { server: https://kubernetes.default.svc, namespace: "!argocd" }      # (a lista: apps.tf)
    # … gateway, envoy-gateway-system, monitoring, default, kube-public, kube-node-lease
  clusterResourceWhitelist:      # cluster szintű objektumból CSAK Namespace (a CreateNamespace miatt)
    - { group: "", kind: Namespace }
```

| Szabály                                 | Mit véd ki                                                                    |
| --------------------------------------- | ----------------------------------------------------------------------------- |
| `sourceRepos`: csak a projekt repója    | egy Application nem húzhat be idegen repóból manifesteket                     |
| `!` tiltások (a deny mindig nyer)       | egy `kube-system` vagy `monitoring` nevű mappa nem írhatja felül a platformot |
| `clusterResourceWhitelist`: `Namespace` | nincs `ClusterRole`, `ClusterRoleBinding` (egy `cluster-admin` kötés!), CRD   |

**Miért kell a `Namespace`, és mi a veszélye.** Az Argo CD a namespace-t maga hozza létre (`CreateNamespace`), a mappa nevével, és a címkéjét (`gateway-access: "true"`) is a platform adja, nem a git. Az eredeti terv szerint ehhez nem kellett engedély, ezért volt üres a whitelist. **Ez tévedés volt** (21.2): a `CreateNamespace` ugyanolyan szinkronizálási feladat, mint bármi más, és az üres lista minden alkalmazást megállított. A veszély viszont valós: a namespace tiltólista **csak namespace-be tartozó** objektumokra érvényes, a cluster szintűeknél az Argo CD **csak a fajtát** nézi, a nevet nem. Egy `monitoring` nevű `Namespace` manifest a gitben átvehetné a valódi `monitoring`-ot, és amikor később kikerül a gitből, a `prune` **törölné**. Ezt zárja el a második zár (20.7).

**Egy alkalmazás a saját namespace-ében még mindig sokat tehet:** Role-t és RoleBindinget hozhat létre, akár a beépített `admin` ClusterRole-ra kötve, de **csak a saját namespace-ében**. Ez a namespace határa (5.2), és szándékos: egy alkalmazás a saját területén önálló.

### 20.4 Az „app of apps” kiskapuja, és miért ApplicationSet

Az elterjedt „app of apps” mintában egy gyökér Application **Application YAML-eket** olvas a gitből. Minden Application YAML-ban van egy `spec.project` mező, és ezt **a YAML írója** választja. A `project: default` értékkel minden korlát megkerülhető: a `default` AppProject-et az Argo CD magától hozza létre, és **bármit bárhová** telepíthet.

|                             | App of apps                 | ApplicationSet (a template)                    |
| --------------------------- | --------------------------- | ---------------------------------------------- |
| Mi van a gitben             | Application YAML-ek         | sima manifestek, alkalmazásonként egy mappában |
| Ki választja a `project`-et | a YAML írója (megkerülhető) | a platform, rögzítve a sablonban               |
| A namespace                 | a YAML-ban                  | a mappa neve                                   |

**Az általános elv:** ha egy jogosultsági döntés (melyik projekt, melyik namespace) a **korlátozott fél kezébe** kerül, az nem korlát. A döntést oda kell tenni, ahova a korlátozott fél nem ír: itt a Terraform által telepített ApplicationSet sablonjába.

### 20.5 A repó elérése: nyilvános most, privát később

Az Argo CD a gitet **olvassa**. Nyilvános repónál ehhez nem kell credential; a template validációja (`https://`) ezt kényszeríti ki. Privát repónál egy **repository Secret** kellene az `argocd` namespace-ben (deploy key vagy GitHub App), csak olvasási joggal, csak erre az egy repóra. A smoke test 8. tesztje pont ezt nézi: az ApplicationSet `ErrorOccurred` feltétele `True` lesz („authentication required”), ha a repót nem éri el.

### 20.6 Finalizer és a lebontás sorrendje

Minden Application kap egy `resources-finalizer.argocd.argoproj.io` finalizert: a törlése addig vár, amíg az Argo CD el nem távolítja mindazt, amit telepített. Ez **jó** (egy kitörölt mappa után nem marad semmi), de egy feltétele van: **az Argo CD-nek futnia kell**. A lebontás ezért:

1. **először** az ApplicationSetet és az Applicationöket törli, és megvárja (az Argo CD még fut, a finalizerek lekerülnek);
2. csak **utána** a projekt namespace-eket (különben a `selfHeal` újra létrehozná őket);
3. és csak a végén magát az Argo CD-t (a `platform` destroy).

Ugyanaz a minta, mint a Karpenter node-jainál (13.4) és az LB controller security groupjainál (17.3): **amit egy controller hozott létre, azt akkor kell törölni, amikor az a controller még fut**, és az eredményre kell várni, nem a parancsra. **De nem a végtelenségig:** a `teardown.sh` 3 percet vár, utána leveszi a beragadt finalizereket, és figyelmeztet (a namespace-eket a következő lépés amúgy is törli).

**A név az Argo CD 3-ban megváltozott** (21.3). A régi `resources-finalizer.argoproj.io` (a legtöbb leírásban még ez szerepel) az új verzióban **semmit nem csinál**: nincs hiba, nincs esemény, az Application örökre „Deleting” marad. Hogy egy adott verzió milyen neveket ismer, a controller binárisából derül ki:

```bash
kubectl -n argocd exec argo-cd-argocd-application-controller-0 -- sh -c \
  "grep -aoE 'resources-finalizer[a-z0-9./-]*' \$(command -v argocd-application-controller) | sort -u"
```

### 20.7 A második zár: ValidatingAdmissionPolicy

Az AppProject-et az Argo CD maga érvényesíti (20.2), és a cluster szintű objektumoknál csak a fajtát nézi. A platform namespace-eit ezért egy **második, a Kubernetes API serverben ülő** szabály védi: egy **ValidatingAdmissionPolicy** (VAP), a `gitops-apps` chart `namespace-guard.yaml` fájljában.

```yaml
kind: ValidatingAdmissionPolicy
spec:
  failurePolicy: Fail                       # ha nem értékelhető ki, elutasít
  matchConstraints:                         # namespace létrehozás, módosítás, törlés
    resourceRules: [ { apiGroups: [""], apiVersions: ["v1"], operations: [CREATE, UPDATE, DELETE], resources: [namespaces] } ]
  matchConditions:                          # csak az argocd namespace ServiceAccountjaira
    - expression: 'request.userInfo.username.startsWith("system:serviceaccount:argocd:")'
  validations:                              # a lista: a deniedNamespaces (apps.tf)
    - expression: '!(request.name in ["default","kube-system",…,"monitoring","argocd"])'
```

| Tulajdonság                       | Miért fontos                                                                                                |
| --------------------------------- | ----------------------------------------------------------------------------------------------------------- |
| Beépített (GA 1.30 óta)           | nincs külön controller (mint a Kyverno vagy a Gatekeeper), nincs mit frissíteni vagy ami leállhat           |
| Az API server érvényesíti         | egy Argo CD hiba, egy rossz manifest vagy egy közvetlen hívás az Argo CD ServiceAccountjával sem kerüli meg |
| `matchConditions` a felhasználóra | rád és a Terraformra nem vonatkozik: a platform továbbra is kezelheti a saját namespace-eit                 |
| `failurePolicy: Fail`             | biztonsági szabálynál a „nem tudom eldönteni” = nem                                                         |

**Így ellenőrizheted, módosítás nélkül:** a `--dry-run=server` végigviszi a kérést a teljes ellenőrzési láncon (hitelesítés, RBAC, admission), de nem ment semmit; a `--as` egy másik identitás nevében kérdez.

```bash
SA=system:serviceaccount:argocd:argocd-application-controller
kubectl label ns monitoring x=1 --dry-run=server --as=$SA   # Forbidden: ValidatingAdmissionPolicy ... denied
kubectl label ns hello x=1 --dry-run=server --as=$SA        # labeled (server dry run)
kubectl label ns monitoring x=1 --dry-run=server            # te: labeled
```

**Az elv:** egy széles jogú helyettes (20.1) korlátját oda kell tenni, ahol **nem ő** dönt. Az AppProject az Argo CD saját szabálya; a VAP a Kubernetesé. A kettő együtt mélységi védelem (defense in depth): ha az egyik hibázik, a másik még megfog.

---

## 21. A második éles futás tanulságai jogosultsági szemmel

Az éles teszt 2-ben (2026-12-17) minden be volt kapcsolva. Öt hibát talált, ebből három jogosultsági vagy annak látszott. Egyiket sem mutatta a `plan`, a linterek, a `helm template` vagy a CI.

### 21.1 A Karpenter csak on-demand node-ot indított (egy hiányzó service-linked role)

- **Tünet:** mindkét app node `on-demand`, pedig a NodePool a spotot preferálja.
- **Ok:** az `AWSServiceRoleForEC2Spot` hiányzott; a Karpenter policyja nem hozhatja létre, és a hibát (`AuthFailure.ServiceLinkedRoleCreationNotPermitted`) csak a saját logjába írta, a tartalék on-demand indítás pedig sikerült.
- **Javítás:** egyszeri létrehozás; az `apply-all.sh` ellenőrzi (13.4).
- **Tanulság:** egy **service-linked role** a szolgáltatás saját identitása (mint a 18.1 service role-jai, de az AWS kezeli). Egy tartalék út (fallback) eltakarja a hibát: azt kell ellenőrizni, **mi** indult el, nem azt, hogy **valami** elindult.

### 21.2 `resource :Namespace is not permitted in project` (egy téves feltételezés)

- **Ok:** a `CreateNamespace` az Argo CD-ben szinkronizálási feladat, az AppProject ugyanúgy ellenőrzi, mint bármi mást. Az üres whitelist ezért minden alkalmazást megállított.
- **Javítás:** a whitelist engedi a `Namespace`-t, a VAP (20.7) pedig elzárja a platform namespace-eit.
- **Tanulság:** egy másik program belső működéséről szóló feltételezést **tesztelni** kell, nem tényként leírni. A javítás nyitott egy rést (a név nem számít), és a rést egy **másik rétegben** zártuk be.

### 21.3 Az Application örökre „Deleting” maradt (nem jogosultság, de annak látszott)

- **Tünet:** a mappa törlése után az Application megkapta a `deletionTimestamp`-et, és semmi más nem történt. Nem volt `Forbidden`, `DeletionError` vagy esemény.
- **Kizárva, egyenként:** a jogosultság (az Argo CD RBAC-ja gyakorlatilag minden), egy beragadt `operation`, a controller sora (újraindítás), a shardok, a forrás útvonala, az ApplicationSet (kézi Applicationökkel is beragadt).
- **Ok:** az Argo CD 3 új finalizer nevet használ (20.6); a régit csendben figyelmen kívül hagyja.
- **Tanulság:** ha nincs hibaüzenet, az nem jelenti, hogy nincs hiba. A „miért nem történik semmi” kérdésnél a **debug log** (`controller.log.level: debug`) és a **futó verzió** (itt: a bináris) az igazság forrása, nem a leírások.
