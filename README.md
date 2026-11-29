# rogerbertan.github.io

Blog pessoal, publicado em <https://bertan.tech>.

Construído com [Jekyll](https://jekyllrb.com/) e o tema
[Chirpy](https://github.com/cotes2020/jekyll-theme-chirpy).

## Requisitos

- Ruby 3.3 (fixado em `.ruby-version`, gerenciado via [rbenv](https://github.com/rbenv/rbenv))

O tema vem da gem `jekyll-theme-chirpy`, então não há passo de build de assets.

## Rodando localmente

```bash
make install    # bundle install
make serve      # sobe o servidor em http://localhost:4000
make test       # builda em modo produção e valida com htmlproofer
```

`make help` lista todos os comandos.

## Escrevendo

Posts vão em `_posts/`, nomeados como `AAAA-MM-DD-titulo.md`. Rascunhos ficam em
`_drafts/` e não são publicados. Para visualizá-los localmente, use
`bundle exec jekyll serve --drafts`.

Front matter mínimo:

```yaml
---
title: Título do post
date: 2026-01-01 10:00:00 -0300
categories: [Categoria, Subcategoria]
tags: [tag1, tag2]
---
```

## Escrevendo em dois idiomas

O site tem português na raiz e inglês sob `/en/`. O Chirpy traduz menus,
datas e "min read" a partir do `lang` da página. A tagline e a descrição em
português vêm do `_config.yml`, e as em inglês, de `_data/i18n.yml`.

Para traduzir um post:

1. Crie o arquivo em `_posts/en/`, com slug próprio em inglês, por exemplo
   `_posts/en/AAAA-MM-DD-slug-em-ingles/AAAA-MM-DD-slug-em-ingles.md`.
   O `lang: en` e o permalink `/en/posts/:title/` vêm do `_config.yml`.
2. Dê o mesmo `ref` às duas versões. É ele que liga PT e EN para o seletor de
   idioma, o link de tradução abaixo do título e o `hreflang`:

   ```yaml
   ref: nome-curto-do-post
   ```

3. Mantenha as mesmas `categories` e `tags` nas duas versões, para que as
   páginas de tag e categoria tenham par no outro idioma.
4. Aponte os links internos do post EN para as versões EN, em `/en/posts/...`.

Post sem tradução aparece só no idioma em que foi escrito, e o seletor leva
para a home do outro idioma.

O i18n usa cópias de alguns layouts e includes do Chirpy v7.6.0, em
`_layouts/` e `_includes/`. Cada cópia diz no topo de qual arquivo do tema
veio. Ao atualizar o tema, compare essas cópias com a versão nova usando
`git diff --no-index`. O plugin `_plugins/i18n.rb` gera as páginas de
tag e categoria em inglês.

## Deploy

O push para `main` dispara o workflow `.github/workflows/pages-deploy.yml`,
que builda e publica no GitHub Pages.

## Licença

O tema Chirpy é MIT, © 2019 Cotes Chung. Veja [LICENSE](LICENSE).
O conteúdo dos posts é © Roger Bertan.
