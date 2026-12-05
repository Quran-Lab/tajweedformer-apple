/* SDK 4.1.0: the vendored open reader under names of the SDK's own, so an app
 * that links the open reader too (its zf_tajweed_reference_* names) links: every function of reference.c is renamed
 * here for the Swift side, and by the same defines (Package.swift cSettings) for reference.c itself, which stays a byte
 * copy. */
#ifndef CTAJWEEDREFERENCE_H
#define CTAJWEEDREFERENCE_H

#ifndef zf_tajweed_reference_open
#define zf_tajweed_reference_open tfa_reference_open
#endif
#ifndef zf_tajweed_reference_open_memory
#define zf_tajweed_reference_open_memory tfa_reference_open_memory
#endif
#ifndef zf_tajweed_reference_close
#define zf_tajweed_reference_close tfa_reference_close
#endif
#ifndef zf_tajweed_reference_ayah_count
#define zf_tajweed_reference_ayah_count tfa_reference_ayah_count
#endif
#ifndef zf_tajweed_reference_units
#define zf_tajweed_reference_units tfa_reference_units
#endif
#ifndef zf_tajweed_reference_tokens_sha256
#define zf_tajweed_reference_tokens_sha256 tfa_reference_tokens_sha256
#endif
#ifndef zf_tajweed_reference_open_with
#define zf_tajweed_reference_open_with tfa_reference_open_with
#endif
#ifndef zf_tajweed_reference_open_memory_with
#define zf_tajweed_reference_open_memory_with tfa_reference_open_memory_with
#endif
#ifndef zf_tajweed_reference_build_begin
#define zf_tajweed_reference_build_begin tfa_reference_build_begin
#endif
#ifndef zf_tajweed_reference_build_put
#define zf_tajweed_reference_build_put tfa_reference_build_put
#endif
#ifndef zf_tajweed_reference_build_end
#define zf_tajweed_reference_build_end tfa_reference_build_end
#endif
#ifndef zf_tajweed_reference_build_abort
#define zf_tajweed_reference_build_abort tfa_reference_build_abort
#endif
#ifndef zf_tajweed_reference_has_all
#define zf_tajweed_reference_has_all tfa_reference_has_all
#endif
#ifndef zf_tajweed_reference_unit_flags
#define zf_tajweed_reference_unit_flags tfa_reference_unit_flags
#endif
#ifndef zf_tajweed_reference_madd
#define zf_tajweed_reference_madd tfa_reference_madd
#endif
#ifndef zf_tajweed_reference_word_forms
#define zf_tajweed_reference_word_forms tfa_reference_word_forms
#endif
#ifndef zf_tajweed_reference_form
#define zf_tajweed_reference_form tfa_reference_form
#endif
#ifndef zf_tajweed_reference_cross_ayah
#define zf_tajweed_reference_cross_ayah tfa_reference_cross_ayah
#endif
#ifndef zf_tajweed_reference_name_count
#define zf_tajweed_reference_name_count tfa_reference_name_count
#endif
#ifndef zf_tajweed_reference_name
#define zf_tajweed_reference_name tfa_reference_name
#endif
#ifndef zf_tajweed_reference_ayah_json
#define zf_tajweed_reference_ayah_json tfa_reference_ayah_json
#endif

#include "zf_tajweed.h"

#endif /* CTAJWEEDREFERENCE_H */
