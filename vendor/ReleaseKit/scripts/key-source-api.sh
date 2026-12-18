# shellcheck shell=bash
# shellcheck disable=SC2034 # read by whoever sources this
# What an installed key source and ReleaseKit hold each other to, kept from
# 0.4.0 on: a later release may add a name here, but never changes what one
# means, and a new behaviour gets a new name (README.md, "The 1Password wait,
# for a key source"). A name is taken away only as a break the README's "What
# X breaks" records, as 0.10.0 took away the hook runner (below): a key source
# that still guards on a name taken away defines nothing, so it reads as too
# old and the key comes from 1Password at this machine. It is vendored with the
# scripts, so a key source's own check can source it from
# vendor/ReleaseKit/scripts/ and hold its file to these names. Nothing of
# ReleaseKit's sources it.

# The functions a key source may call, each as the README says.
RK_KEY_SOURCE_API_CALLS=(
  rk_op_ask rk_op_say_ended rk_op_signed_out rk_signing_at_machine
  rk_op_now rk_op_sleep rk_op_left rk_op_pause rk_op_bound rk_op_wait_words
  rk_op_say_waiting
)

# The wait's inputs, which it sets in locals, and its outputs and constant,
# which it reads.
RK_KEY_SOURCE_API_WAIT=(
  RK_OP_WAIT RK_OP_TRIES RK_OP_PAUSE
  RK_OP_ERROR RK_OP_ENDED RK_OP_SIGN_IN_ADVICE
)

# The app's settings it maps onto the wait's inputs.
RK_KEY_SOURCE_API_SETTINGS=(RK_SIGNING_WAIT RK_SIGNING_TRIES RK_SIGNING_PAUSE)

# The functions it defines, which ReleaseKit calls: the first three required,
# the last two optional (rk_key_source_help came in 0.6.0). A changed one is a
# new name, which the loader requires.
RK_KEY_SOURCE_API_SLOTS=(rk_key_source rk_key_done rk_key_source_possible rk_key_source_way rk_key_source_help)

# What its slots and its top level set: rk_key_source's answer (RK_KEY_VIA,
# local or remote, and RK_KEY_PASSWORD for remote), and the file's two
# declarations.
RK_KEY_SOURCE_API_ANSWERS=(RK_KEY_VIA RK_KEY_PASSWORD RK_KEY_SOURCE_COMMAND RK_KEY_SOURCE_NAME)

# The app's hooks it may run: none. The one there was, rk_fetch_failed, the
# app's advice once 1Password at this machine gave up, went in 0.7.0, and the
# hook runner a key source ran it through went in 0.10.0.
RK_KEY_SOURCE_API_HOOKS=()
