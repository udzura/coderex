SPINEL ?= spinel
RUBY ?= ruby

coderex: coderex.rb
	$(SPINEL) --jobs=1 $< -o $@

.PHONY: test
test: coderex
	$(RUBY) test/notify_test.rb
