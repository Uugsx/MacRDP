if(NOT DEFINED APP)
	message(FATAL_ERROR "APP must point to a macOS application bundle")
endif()

include(BundleUtilities)

set(BU_CHMOD_BUNDLE_ITEMS ON)
set(BU_COPY_FULL_FRAMEWORKS TRUE)

fixup_bundle("${APP}" "" "${SEARCH_DIRS}")
