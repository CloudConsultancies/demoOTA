#!/usr/bin/env python3
"""One SPDX document of the recipes in a released image, for a scanner (#119).

    scripts/sbom-merge.py <spdx dir> <out.spdx.json>

Yocto's create-spdx writes many SPDX 2.2 documents per image (the
<image>.spdx.tar.zst of a release, unpacked in <spdx dir>):

- the image's document: one package (the image), which CONTAINS each
  installed package, a reference into that package's own document
- a document per package (curl, libcurl4, ...): no CPE, but GENERATED_FROM
  its recipe, a reference into the recipe's document
- a document per recipe (recipe-curl): the recipe's name, version and
  CPEs, the identifiers the NVD knows the product by

A scanner reading one document finds only the image, so this follows the
references (by document namespace, not file name) and writes one document
with a package per recipe in the image, its version and CPEs: what Grype
matches. Native and cross recipes, built for the build host only, are not
installed, so they don't appear. Recipes without a CPE (our own) are kept
and listed on stderr: they can't be matched.
Python 3 standard library only.
"""
import json
import pathlib
import sys


def load(directory):
    """Every document in the directory, by its namespace."""
    docs = {}
    for path in pathlib.Path(directory).glob("*.spdx.json"):
        with open(path, encoding="utf-8") as f:
            doc = json.load(f)
        docs[doc["documentNamespace"]] = doc
    return docs


def resolve(docs, doc, ref):
    """The document and element a reference "DocumentRef-x:SPDXRef-y" names."""
    doc_id, _, element = ref.partition(":")
    for ext in doc.get("externalDocumentRefs", []):
        if ext["externalDocumentId"] == doc_id:
            return docs.get(ext["spdxDocument"]), element
    return None, element


def image_document(docs):
    images = [d for d in docs.values()
              if any(p["SPDXID"].startswith("SPDXRef-Image-") for p in d.get("packages", []))]
    if len(images) != 1:
        sys.exit(f"Expected one image document, found {len(images)}")
    return images[0]


def recipes(docs):
    image = image_document(docs)
    found = {}
    for rel in image.get("relationships", []):
        if rel["relationshipType"] != "CONTAINS":
            continue
        pkg_doc, pkg_id = resolve(docs, image, rel["relatedSpdxElement"])
        if pkg_doc is None:
            sys.exit(f"Package document missing for {rel['relatedSpdxElement']}")
        for prel in pkg_doc.get("relationships", []):
            if prel["relationshipType"] != "GENERATED_FROM" or prel["spdxElementId"] != pkg_id:
                continue
            recipe_doc, recipe_id = resolve(docs, pkg_doc, prel["relatedSpdxElement"])
            if recipe_doc is None:
                continue
            for p in recipe_doc.get("packages", []):
                if p["SPDXID"] == recipe_id:
                    found[recipe_id] = p
    return image, found


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    docs = load(sys.argv[1])
    image, found = recipes(docs)
    image_pkg = next(p for p in image["packages"] if p["SPDXID"].startswith("SPDXRef-Image-"))
    packages, relationships = [image_pkg], []
    no_cpe = []
    for recipe_id, p in sorted(found.items(), key=lambda item: item[1]["name"]):
        # Yocto writes the type as a URI, which Grype (Syft) ignores: the
        # SPDX 2.2 name is cpe23Type
        refs = [{"referenceCategory": "SECURITY", "referenceType": "cpe23Type",
                 "referenceLocator": r["referenceLocator"]}
                for r in p.get("externalRefs", []) if r.get("referenceType", "").endswith("cpe23Type")]
        if not refs:
            no_cpe.append(p["name"])
        packages.append({
            "SPDXID": recipe_id,
            "name": p["name"],
            "versionInfo": p.get("versionInfo") or "NOASSERTION",
            "downloadLocation": "NOASSERTION",
            "licenseConcluded": p.get("licenseConcluded", "NOASSERTION"),
            "licenseDeclared": p.get("licenseDeclared", "NOASSERTION"),
            "copyrightText": "NOASSERTION",
            "supplier": p.get("supplier", "NOASSERTION"),
            "externalRefs": refs,
        })
        relationships.append({"spdxElementId": image_pkg["SPDXID"],
                              "relationshipType": "CONTAINS",
                              "relatedSpdxElement": recipe_id})
    relationships.insert(0, {"spdxElementId": "SPDXRef-DOCUMENT",
                             "relationshipType": "DESCRIBES",
                             "relatedSpdxElement": image_pkg["SPDXID"]})
    merged = {
        "spdxVersion": "SPDX-2.2",
        "dataLicense": "CC0-1.0",
        "SPDXID": "SPDXRef-DOCUMENT",
        "name": image["name"] + "-recipes",
        "documentNamespace": image["documentNamespace"] + "-recipes",
        "creationInfo": image["creationInfo"],
        "packages": packages,
        "relationships": relationships,
    }
    with open(sys.argv[2], "w", encoding="utf-8") as f:
        json.dump(merged, f, indent=1)
    print(f"{len(found)} recipes in {image['name']}, {len(no_cpe)} without a CPE: "
          f"{', '.join(no_cpe) or '-'}", file=sys.stderr)


if __name__ == "__main__":
    main()
