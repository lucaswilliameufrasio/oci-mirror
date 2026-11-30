# oci-mirror

Copia imagens de container para o registry que a empresa já tem. O CI passa a puxar de lá. O Docker Hub entra na conta só nessa cópia.

Copy container images into the registry you already run (GHCR, Gitea, Harbor, or another OCI registry) so the rest of CI does not pull them from Docker Hub. The same list can drop old tags and estimate what the copy stores.

O script é `scripts/mirror.sh`. O workflow do GitHub publica no GHCR. O do Gitea publica no registry de pacotes do Gitea. Os dois chamam o mesmo script.

## O limite, em números

Consulta em 30 de novembro de 2026, em [Docker Hub pull usage and limits](https://docs.docker.com/docker-hub/usage/pulls/):

| Quem puxa | Limite a cada 6 horas |
| --- | --- |
| Anônimo | 100 por endereço IPv4, ou por subnet IPv6 /64 |
| Docker Personal, autenticado | 200 |
| Pro, Team, Business | sem limite de pull, com fair use |

Um pull de imagem multi-arch conta uma vez por arquitetura. O runner hospedado do GitHub sai por um endereço compartilhado com outros jobs, então o limite anônimo acaba rápido. Autenticar passa a conta para o usuário. O contador sobe quando o manifesto é baixado. Cache de layer no runner não mexe nesse contador.

A página de preço da Docker, consultada no mesmo dia, descreve o Personal como 100 pulls por hora. A tabela acima é a da documentação de pulls.

A cópia com `skopeo copy --all` traz todas as arquiteturas e mantém o digest do manifesto. `docker pull` no runner guarda só a arquitetura daquela máquina.

## Antes do primeiro comando

- Um registry de destino em que você pode publicar: `ghcr.io`, o container registry do Gitea, Harbor, ou outro OCI.
- `git` e `bash` 4 ou mais novo.
- Para a execução de verdade, o pacote `skopeo`. O `--dry-run` não precisa dele.
- A lista de imagens num arquivo. O exemplo abaixo ainda tem `YOUR_ORG`. O script recusa esse destino e não copia nada.

## 1. Monte a lista

No repositório que vai fazer a cópia (pode ser privado; este aqui é só o modelo):

```sh
cp images.txt.example images.txt
```

Abra `images.txt` e troque `YOUR_ORG` e os nomes. Cada linha é a origem e o destino, com um espaço no meio, sem `docker://`:

```text
docker.io/library/alpine:3.21 ghcr.io/acme/mirror/alpine:3.21
```

No Gitea o destino tem o host de vocês:

```text
docker.io/library/alpine:3.21 git.empresa.net/acme/alpine:3.21
```

Para fixar o digest, troque a tag da origem:

```text
docker.io/library/alpine@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef ghcr.io/acme/mirror/alpine:3.21
```

O digest real sai de uma consulta, que conta no limite:

```sh
skopeo inspect --no-tags --format '{{.Digest}}' docker://docker.io/library/alpine:3.21
```

A linha tem de mostrar `sha256:` e 64 hexadecimais. Use esse valor no lugar do exemplo. Grave o arquivo. Não coloque senha nele.

## 2. Veja o plano

Na raiz deste repositório, com o `images.txt` já editado:

```sh
./scripts/mirror.sh --dry-run images.txt
```

Cada imagem imprime uma linha `plano: ORIGEM -> DESTINO`. Não aparece `copiado:`. Se o destino ainda tiver `YOUR_ORG`, `example.com` ou `CHANGEME`, a linha é `recusando destino: ... (troque o placeholder)` e o comando termina com erro. Nesse caso, volte ao passo 1. Nada foi copiado.

## 3. Publique pelo GitHub Actions

No repositório, em **Settings → Secrets and variables → Actions**, crie:

| Segredo | Valor |
| --- | --- |
| `DOCKERHUB_USERNAME` | usuário do Docker Hub |
| `DOCKERHUB_TOKEN` | access token do Docker Hub, não a senha da conta |

O destino usa o `GITHUB_TOKEN` do próprio job, com `packages: write`. Não crie segredo para o GHCR.

O workflow está em `.github/workflows/mirror.yml`. Ele roda quando `images.txt` muda na `main`, e também na aba **Actions → Espelhar imagens → Run workflow**.

No fim do log, a linha de sucesso é:

```text
pronto: N copiadas, M puladas
```

`copiado:` é uma imagem nova no destino. `pulado:` com `sem consultar a origem` é um digest que o destino já tem: essa execução não falou com o Docker Hub para essa imagem. `pulado:` com `a origem foi consultada` é uma tag que já estava igual.

Na primeira publicação o pacote no GHCR fica privado e ligado ao repositório. Quem for puxar de outro lugar precisa de permissão no pacote, ou de a visibilidade mudar para pública nas configurações do pacote.

## 4. Aponte o resto do CI para a cópia

Nos outros workflows, a imagem passa a ser a do destino. Esse job não entra no Docker Hub:

```yaml
permissions:
  contents: read
  packages: read

steps:
  - name: Entrar no GHCR
    run: |
      echo "${{ secrets.GITHUB_TOKEN }}" | docker login ghcr.io -u "${{ github.actor }}" --password-stdin
  - name: Puxar a cópia
    run: docker pull ghcr.io/acme/mirror/alpine:3.21
```

## Gitea Actions

O mesmo `scripts/mirror.sh` e o workflow `.gitea/workflows/mirror.yml`.

O token automático do job (`GITEA_TOKEN` / `GITHUB_TOKEN`) não publica no registry de pacotes. Isso ainda está em aberto na documentação do Gitea, consultada em 28 de novembro de 2026: [Compared to GitHub Actions](https://docs.gitea.com/usage/actions/comparison). Crie um personal access token com permissão de package em leitura e escrita.

Em **Settings → Actions → Secrets** do repositório:

| Segredo | Valor |
| --- | --- |
| `DOCKERHUB_USERNAME` | usuário do Docker Hub |
| `DOCKERHUB_TOKEN` | access token do Docker Hub |
| `REGISTRY_USERNAME` | usuário do Gitea |
| `REGISTRY_TOKEN` | o PAT de package |

O runner precisa do label `ubuntu-latest`, ou você troca `runs-on` no workflow para o label que o runner de vocês registra. A action de checkout é `builtin:checkout`, que vem no runner e não baixa nada do GitHub.

O destino na lista é `host-do-gitea/dono/imagem:tag`. O log de sucesso é o mesmo `pronto: N copiadas, M puladas`.

Se a instância for antiga e recusar `workflow_dispatch.inputs`, apague o bloco `inputs` e a linha `MIRROR_DRY_RUN`. O resto do arquivo continua válido.

## Rodar na sua máquina

O `--dry-run` do passo 2 já mostrou o plano. A cópia de verdade pede o `skopeo` instalado (`skopeo --version` imprime a versão). Se o comando não existir, instale o pacote `skopeo` da distribuição.

A senha é digitada no prompt, não vai para o arquivo:

```sh
read -r SOURCE_USERNAME
read -r -s SOURCE_PASSWORD
read -r DEST_USERNAME
read -r -s DEST_PASSWORD
export SOURCE_USERNAME SOURCE_PASSWORD DEST_USERNAME DEST_PASSWORD
./scripts/mirror.sh images.txt
```

O `read -s` não mostra o token. As variáveis ficam na sessão até você fechar o terminal. A linha final é `pronto: N copiadas, M puladas`. Se alguma imagem falha, a linha é `falhou: N de T` e o comando termina com erro. As imagens seguintes da lista ainda são tentadas.

`PRESERVE_DIGESTS=0` segue em frente quando o destino reescreve o manifesto. O digest no destino pode ser outro. O padrão é recusar essa cópia.

`MIRROR_TLS_VERIFY=false` aceita um registry sem TLS válido. O padrão verifica o certificado.

## Tag que se move

Uma linha com digest que o destino já tem não consulta a origem de novo. Uma tag (`:3.21`, `:latest`) consulta a origem toda vez que o workflow roda, e a cópia multi-arch conta um pull por arquitetura.

Para repetir isso, acrescente no `on:` do workflow, nos dois arquivos se você usar os dois:

```yaml
schedule:
  - cron: "0 6 * * 1"
```

Isso é segunda-feira às 06:00 UTC. Uma conta Personal tem 200 pulls a cada 6 horas para essa conta inteira, não só para este job.

## Rotação das tags

`scripts/rotate.sh` apaga tags velhas no destino. A tag que está no `images.txt` fica. A idade não é a data de build da imagem: é a primeira vez que o script viu a tag. Uma base antiga espelhada hoje não sai na hora.

Antes do primeiro comando desta seção, o `images.txt` já está editado (passo 1) e o `skopeo` responde a `skopeo --version`. Também precisa de `python3 --version`.

1. Copie a política e troque os números se quiser:

```sh
cp rotation.txt.example rotation.txt
```

`keep_last 5` guarda cinco tags além das que estão na lista. `max_age_days 90` guarda o que foi visto há 90 dias ou menos. Com as duas regras, uma tag só sai se falhar as duas. Apague a linha que você não for usar.

2. Veja o plano. Este comando fala com o destino e não apaga nada:

```sh
./scripts/rotate.sh images.txt
```

A tag da lista imprime `plano: manter ghcr.io/acme/mirror/alpine:3.21 (está na lista)`. Uma tag que ainda não foi registrada imprime `plano: manter ... (primeira vez)`. Nada de `apagada:`. Se aparecer `recusando destino:`, volte ao passo 1 da cópia. Se aparecer `pulado: ... (nenhuma tag da lista está no destino)`, o nome da tag no `images.txt` não está no registry: o script não apaga esse repositório.

3. Registre as tags. A primeira execução com `--apply` só grava `rotation-seen.txt`. A linha final é:

```text
pronto: 0 apagadas, N mantidas
```

```sh
./scripts/rotate.sh --apply images.txt
```

Grave `rotation-seen.txt` no repositório de vocês. Sem esse arquivo, a execução seguinte trata toda tag como primeira vez e não apaga nada. O arquivo não tem senha.

4. Mais tarde, rode de novo sem `--apply`. Agora pode aparecer `plano: apagar ghcr.io/acme/mirror/alpine:1.0`. Confira essa linha. Se o nome não for uma tag que pode sair, responda parando aqui: não rode o comando seguinte.

5. Apague:

```sh
./scripts/rotate.sh --apply images.txt
```

A linha de uma tag removida é `apagada:`. A final, se nenhuma falhou, é `pronto: N apagadas, M mantidas`. Também aparece `aviso: apagar a tag não libera disco até o garbage collector do registry`. O registry é que libera o byte, no ciclo de coleta dele.

No GitHub Actions o workflow é **Actions → Rotacionar tags → Run workflow**. O campo de apagar vem desligado: o log mostra o plano. Para apagar, marque o campo e rode de novo. O destino é o `GITHUB_TOKEN`, com `packages: write`. No fim de uma execução que apagou ou registrou, o log pede para gravar `rotation-seen.txt`. O job não faz esse commit.

No Gitea o arquivo é `.gitea/workflows/rotate.yml`. Vale o mesmo PAT de package do espelho (`REGISTRY_USERNAME` e `REGISTRY_TOKEN`). Se a instância recusar `inputs`, apague o bloco `inputs` e a linha `ROTATE_APPLY`. Sem eles o workflow só mostra o plano.

Uma tag nomeada só por digest não protege nada: o script recusa apagar esse repositório. Ponha na lista a tag que o CI usa.

## Relatório de uso e custo

`scripts/report.sh` lê o manifesto no destino e soma o tamanho comprimido que o manifesto declara. Não baixa a imagem e não consulta a origem, então não gasta pull do Docker Hub.

1. O plano não precisa de `skopeo`:

```sh
./scripts/report.sh --dry-run images.txt
```

Cada destino imprime `plano: medir ghcr.io/acme/mirror/alpine:3.21`. A última linha é `pronto: N a medir`.

2. Meça. `python3 --version` tem de responder. A senha é a do destino, digitada no prompt:

```sh
read -r DEST_USERNAME
read -r -s DEST_PASSWORD
export DEST_USERNAME DEST_PASSWORD
./scripts/report.sh images.txt
```

A última linha é `pronto: relatório`. Leia assim:

- `imagem: REF bytes=N plataformas=linux/amd64,linux/arm64` é o tamanho daquela cópia. Um blob repetido entre arquiteturas entra uma vez.
- `blobs únicos: N, BYTES bytes` é o que está guardado se o registry deduplica por digest. Duas imagens que usam o mesmo blob contam uma vez aqui.
- `custo armazenamento/mês: US$ 0.00` usa GB decimal (`1000^3`) e assume que esse byte fica o mês inteiro. Não é a fatura hora a hora do GitHub.
- `egresso/mês: 0 bytes, US$ 0.00 (0 pulls por imagem)` fica em zero até você dizer quantos pulls cada imagem recebe.
- `ghcr: armazenamento e transferência de container gratuitos; muda com aviso de 1 mês` é a regra do container registry em 30 de novembro de 2026. A cota de Packages (500 MB no Free, por exemplo) não entra nesse número.
- `comparação: Docker Team anual US$ 15 por usuário/mês` é o preço de assento na [página de preço da Docker](https://www.docker.com/pricing/), no mesmo dia. Não é o custo de guardar a imagem. Pro estava US$ 9 no anual e US$ 11 no mensal; Team US$ 16 no mensal; Business US$ 24 no anual.

Para estimar egresso, ou para um registry que cobra por GB, copie o exemplo e edite os números:

```sh
cp costs.env.example costs.env
```

No `costs.env`, `PULLS_PER_MONTH=4` significa quatro pulls de cada imagem por mês. Um blob compartilhado conta de novo em cada imagem que o puxa. Rode:

```sh
./scripts/report.sh --costs costs.env images.txt
```

A linha `tarifas:` mostra o número que entrou na conta. `a tarifa acima é a do arquivo` deixa claro que aquele US$/GB não saiu da tabela do GHCR. A documentação do GitHub não publica esse valor; aponta a [calculadora](https://github.com/pricing/calculator?feature=packages).

O aviso do relatório é `aviso: apagar uma tag não reduz este número até o garbage collector do registry`.

No GitHub Actions: **Actions → Relatório de uso → Run workflow**. O job só lê o pacote (`packages: read`) e usa o `GITHUB_TOKEN`. Se existir `costs.env` no repositório, o job passa `--costs`. Sem `images.txt`, a linha é `nada a relatar: images.txt ausente`.

No Gitea, `.gitea/workflows/report.yml` usa o mesmo PAT de package.

## Rotação do token

O token do registry fica no segredo do CI. Não fica no repositório.

1. No Docker Hub ou no Gitea, crie um access token novo. Não apague o antigo ainda.
2. No GitHub, em **Settings → Secrets and variables → Actions**, atualize `DOCKERHUB_TOKEN`. No Gitea, atualize `REGISTRY_TOKEN`.
3. Rode **Espelhar imagens** uma vez. A última linha tem de ser `pronto: N copiadas, M puladas`. Se for `falha ao autenticar`, o segredo novo não entrou. Pare e não revogue o token antigo.
4. Quando o log mostrar `pronto:`, revogue o token antigo na tela do registry.

O token novo não aparece no log. Se uma mensagem de erro trouxer a senha, o script troca por `***`.

## O que o teste cobre

Sem rede e sem registry:

```sh
./scripts/mirror_test.sh
./scripts/rotate_test.sh
./scripts/report_test.sh
```

Cada um termina com `pronto: testes`. O workflow `.github/workflows/test.yml` roda os três e o `shellcheck`.

## Arquivos para levar ao repositório de vocês

- `scripts/common.sh`
- `scripts/mirror.sh`
- `scripts/rotate.sh`
- `scripts/report.sh`
- `scripts/report_sum.py`
- `images.txt` (a lista de vocês, não o example)
- `rotation.txt` (a política de vocês, não o example)
- `rotation-seen.txt` (depois da primeira execução com `--apply`)
- `costs.env` (opcional; só se a tarifa não for a padrão)
- `.github/workflows/mirror.yml`, `rotate.yml` e `report.yml` para GitHub
- `.gitea/workflows/mirror.yml`, `rotate.yml` e `report.yml` para Gitea

Uma execução usa uma credencial de origem e uma de destino. As imagens são copiadas uma por vez.
