# shellcheck shell=bash
# shellcheck disable=SC2034 # read by whoever sources this
# What an installed approval source and ReleaseKit hold each other to: a later
# release may add a name here, but never changes what one means, and a new
# behaviour gets a new name (README.md, "An installed approval source"); a name
# taken off is refused when called, never given another meaning. It is
# vendored with the scripts, so an approval source's own check can source it
# from vendor/ReleaseKit/scripts/ and hold its file to these names. Nothing of
# ReleaseKit's sources it.

# The functions an approval source may call, each as the README says. 0.6.0
# took off rk_words_name_app and rk_refuse_unnamed, which held one text at a
# time and now refuse whenever they are called: rk_refuse_unless_named holds
# the whole message and the words quoted from it together. rk_app_name came
# in the release after 0.6.0.
RK_APPROVAL_SOURCE_API_CALLS=(rk_die rk_say rk_usage_die rk_refuse_unless_named rk_refuse_unrelayed rk_relay_help rk_app_name)

# The functions it defines, which bin/release calls: the first two required,
# the last optional. A changed one is a new name, which the loader requires.
RK_APPROVAL_SOURCE_API_SLOTS=(rk_app_option rk_approve rk_approval_help)

# The app's settings it reads.
RK_APPROVAL_SOURCE_API_INPUTS=(RK_APPROVAL_NAMES RK_DISPLAY_NAME RK_TOOL)

# What its slots set: rk_app_option's answer, and the line rk_approve leaves.
RK_APPROVAL_SOURCE_API_OUTPUTS=(RK_OPTION_TAKES RK_RECORD_LINE)

# What its top level may declare: the command its functions run.
RK_APPROVAL_SOURCE_API_DECLARATIONS=(RK_APPROVAL_SOURCE_COMMAND)
