# frozen_string_literal: true

# Gemfile
#
# Bundler dependency file for the ruby-pi gem. Sources gems from RubyGems.org
# and delegates dependency resolution to the gemspec.

source "https://rubygems.org"

gemspec

# Pin versions compatible with Ruby 3.3 without native extension compilation
gem "bigdecimal", "3.1.5"
gem "json", "2.7.2"
gem "faraday-net_http", "~> 3.0"
gem "bundler-audit", "~> 0.9", require: false
gem "rubocop", "~> 1.90", require: false
# parallel 2.1 requires Ruby 3.3; RubyPi supports Ruby 3.2.
gem "parallel", "~> 1.27", require: false
