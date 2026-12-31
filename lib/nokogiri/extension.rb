# frozen_string_literal: true

# The pure-Ruby engine is opt-in, and has to be chosen before Nokogiri is loaded.
if ENV["NOKOGIRI_ENGINE"] == "ruby" && RUBY_PLATFORM != "java"
  if RUBY_VERSION < "3.4"
    raise LoadError, "NOKOGIRI_ENGINE=ruby requires Ruby 3.4 or later, but this is Ruby #{RUBY_VERSION}"
  end

  require_relative "pure"
  return
end

module Nokogiri
  # The implementation in use: "native" (libxml2, or Xerces on JRuby) or "ruby"
  ENGINE = "native"
end

# load the C or Java extension
begin
  # native precompiled gems package shared libraries in <gem_dir>/lib/nokogiri/<ruby_version>
  RUBY_VERSION =~ /(\d+\.\d+)/
  require_relative "#{Regexp.last_match(1)}/nokogiri"
rescue LoadError => e
  if e.message.include?("GLIBC")
    warn(<<~EOM)

      ERROR: It looks like you're trying to use Nokogiri as a precompiled native gem on a system
             with an unsupported version of glibc.

        #{e.message}

        If that's the case, then please install Nokogiri via the `ruby` platform gem:
            gem install nokogiri --platform=ruby
        or, in your Gemfile:
            gem "nokogiri", force_ruby_platform: true

        Please visit https://nokogiri.org/tutorials/installing_nokogiri.html for more help.

    EOM
    raise e
  end

  # use "require" instead of "require_relative" because non-native gems will place C extension files
  # in Gem::BasicSpecification#extension_dir after compilation (during normal installation), which
  # is in $LOAD_PATH but not necessarily relative to this file (see #2300)
  require "nokogiri/nokogiri"
end
