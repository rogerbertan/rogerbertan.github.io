# frozen_string_literal: true

module BlogI18n
  LANG = "en"

  # plural da URL (/tags/, /categories/) => singular do layout e do
  # Jekyll::Archives::Archive#type
  ARCHIVE_KINDS = { "tags" => "tag", "categories" => "category" }.freeze

  def self.config(site, lang)
    site.data.fetch("i18n").fetch(lang)
  end

  def self.archive_ref(kind, name)
    "#{kind}/#{Jekyll::Utils.slugify(name.to_s)}"
  end

  # O jekyll-archives gera uma pagina por tag/categoria juntando todos os
  # posts, sem nocao de idioma, e nao permite um segundo conjunto de
  # permalinks. O slug precisa bater com o filtro `slugify` padrao que os
  # links do Chirpy usam.
  class ArchivePage < Jekyll::PageWithoutAFile
    def initialize(site, kind, name, posts)
      lang = BlogI18n.config(site, LANG)
      slug = Jekyll::Utils.slugify(name)
      super(site, site.source, File.join(lang["prefix"], kind, slug), "index.html")

      data.merge!(
        "layout" => ARCHIVE_KINDS.fetch(kind),
        "title" => name,
        "lang" => LANG,
        "locale" => lang["og_locale"],
        "description" => lang["description"],
        "posts" => posts,
        "ref" => BlogI18n.archive_ref(kind, name)
      )
    end
  end

  class ArchiveGenerator < Jekyll::Generator
    safe true
    priority :low

    def generate(site)
      en_posts = site.posts.docs.select { |post| post.data["lang"] == LANG }

      ARCHIVE_KINDS.each_key do |kind|
        names = en_posts.flat_map { |post| post.data[kind] || [] }.uniq

        names.each do |name|
          posts = en_posts
            .select { |post| (post.data[kind] || []).include?(name) }
            .sort_by(&:date)
            .reverse
          site.pages << ArchivePage.new(site, kind, name, posts)
        end
      end
    end
  end
end

# Ajustes nos posts e paginas EN, feitos logo depois da leitura:
#
# - o jekyll-seo-tag tira o og:locale de `locale` e cai em `lang` ("en");
# - paginas sem description herdariam a site.description, que e PT;
# - o jekyll-paginate pagina um unico indice (a home PT) e so ignora posts
#   com `hidden`. Os posts EN ficam ocultos apenas durante a geracao, quando
#   ele roda, e voltam ao valor original antes de renderizar.
Jekyll::Hooks.register :site, :post_read do |site|
  en = BlogI18n.config(site, BlogI18n::LANG)

  site.pages.each do |page|
    next unless page.data["lang"] == BlogI18n::LANG

    page.data["locale"] ||= en["og_locale"]
    page.data["description"] ||= en["description"]
  end

  site.posts.docs.each do |post|
    next unless post.data["lang"] == BlogI18n::LANG

    post.data["locale"] ||= en["og_locale"]
    post.data["i18n_hidden"] = post.data["hidden"]
    post.data["hidden"] = true
  end
end

Jekyll::Hooks.register :site, :pre_render do |site|
  site.posts.docs.each do |post|
    next unless post.data.key?("i18n_hidden")

    post.data["hidden"] = post.data.delete("i18n_hidden")
  end
end

# As paginas do jekyll-archives nao recebem os defaults do _config.yml.
Jekyll::Hooks.register :site, :pre_render do |site|
  kinds = BlogI18n::ARCHIVE_KINDS.invert

  site.pages.each do |page|
    next unless page.is_a?(Jekyll::Archives::Archive)
    next unless kinds.key?(page.type)

    page.data["lang"] ||= site.config["lang"]
    page.data["ref"] ||= BlogI18n.archive_ref(kinds.fetch(page.type), page.title)
  end
end
