# oci-mirror

Copia imagens de container para o registry que a empresa já tem. O CI passa a puxar de lá. O Docker Hub entra na conta só nessa cópia.

Copy container images into the registry you already run (GHCR, Gitea, Harbor, or another OCI registry) so the rest of CI does not pull them from Docker Hub.

O script é `scripts/mirror.sh`. O workflow do GitHub publica no GHCR. O do Gitea publica no registry de pacotes do Gitea. Os dois chamam o mesmo script.

## O limite, em números

Consulta em 28 de novembro de 2026, em [Docker Hub pull usage and limits](https://docs.docker.com/docker-hub/usage/pulls/):

| Quem puxa | Limite a cada 6 horas |
| --- | --- |
| Anônimo | 100 por endereço IPv4, ou por subnet IPv6 /64 |
| Docker Personal, autenticado | 200 |
| Pro, Team, Business | sem limite de pull, com fair use |

Um pull de imagem multi-arch conta uma vez por arquitetura. O runner hospedado do GitHub sai por um endereço compartilhado com outros jobs, então o limite anônimo acaba rápido. Autenticar passa a conta para o usuário. O contador sobe quando o manifesto é baixado. Cache de layer no runner não mexe nesse contador.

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

## O que o teste cobre

Sem rede e sem registry:

```sh
./scripts/mirror_test.sh
```

A última linha é `pronto: testes`. O workflow `.github/workflows/test.yml` roda o mesmo comando e o `shellcheck`.

## Arquivos para levar ao repositório de vocês

- `scripts/mirror.sh`
- `images.txt` (a lista de vocês, não o example)
- `.github/workflows/mirror.yml` para GitHub
- `.gitea/workflows/mirror.yml` para Gitea

Uma execução usa uma credencial de origem e uma de destino. As imagens são copiadas uma por vez.
