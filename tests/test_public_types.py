"""Static checks that public signatures stay explicit.

Pytest does not collect this module: nothing here is named test_*.
ty still checks it.
"""

from typing import assert_type

import amazon_lunchmoney
from amazon_lunchmoney import main
from amazon_lunchmoney.version import get_version, is_local_source_checkout


def check_public_api() -> None:
    assert_type(amazon_lunchmoney.__version__, str)
    assert_type(get_version(), str)
    assert_type(is_local_source_checkout(), bool)

    assert_type(main(), None)
