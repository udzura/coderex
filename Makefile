SPINEL ?= spinel
RUBY ?= ruby

coderex: coderex.rb tasks.rb done_backoff.rb first_turn.rb skills/coderex-worker/scripts/rex_label.rb
	$(SPINEL) --jobs=1 $< -o $@

.PHONY: test
test: coderex
	$(RUBY) -e 'Dir["test/*_test.rb"].sort.each { |f| require_relative f }'
