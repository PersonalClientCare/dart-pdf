# Encryption key length, missing catalogs, disposed viewer

- **Key length** (`standard_security_handler.dart`): the dictionary's /Length
  only applies to V2/V3 (Table 20). Under V4, /AESV2 is always 128 bits and /V2
  takes the crypt filter's /Length, then the dictionary's, then 128. Writers mix
  up bits and bytes, so a value below 40 is read as bytes. Before, a V4 file
  without /Length was opened with a 40-bit key and reported as password-protected.
- **Missing catalog** (`CosDocument._rebuildCatalog`): recovery puts a new
  catalog and page tree root over the page tree nodes and pages without a
  surviving parent, so a file cut off before its catalog opens with the pages
  that are left. The first incremental save writes both objects
  (`rebuiltObjects`). Not done for a sparse buffer, where the catalog may only
  be unfetched. Without any page `CosDocument.open` still opens the file, and
  `PdfDocument.open` throws instead of the first use of `catalog`.
- **Disposed viewer** (`pdf_viewer.dart`): Select all from a menu that outlived
  the viewer, and the release of a temporary pan after it was removed, no longer
  call `setState` on a disposed state.
