# Validation patch: memoize SolidQueue::Processes::Runnable#mode.
#
# Every call to `mode` ran `(@mode || DEFAULT_MODE).to_s.inquiry`, which
# allocates a fresh String (.to_s) and a fresh ActiveSupport::StringInquirer
# (.inquiry) on every invocation — even though @mode never changes after the
# process boots. heapy diff in the layer-2 investigation showed 376 strings
# and 367 inquirers retained per hour from this single line in the
# dispatcher process alone.
#
# This patch is the minimal upstream-PR-able form: the result is now
# computed once and cached on the instance.
require "solid_queue/processes/runnable"

module SolidQueue
  module Processes
    module Runnable
      private

      def mode
        @_mode_inquiry ||= (@mode || DEFAULT_MODE).to_s.inquiry
      end
    end
  end
end
