require "./spec_helper"
require "http/params"
require "../src/invidious/jobs/base_job"
require "../src/invidious/jobs.cr"
require "../src/invidious/jobs/*"
require "../src/invidious/config"
CONFIG             = Config.from_yaml(File.read("config/config.example.yml"))
MAX_ITEMS_PER_PAGE = 1500

require "../src/invidious/user/preferences"
