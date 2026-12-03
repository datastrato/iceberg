#!/usr/bin/env python3
#
# Licensed to the Apache Software Foundation (ASF) under one
# or more contributor license agreements.  See the NOTICE file
# distributed with this work for additional information
# regarding copyright ownership.  The ASF licenses this file
# to you under the Apache License, Version 2.0 (the
# "License"); you may not use this file except in compliance
# with the License.  You may obtain a copy of the License at
#
#   http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing,
# software distributed under the License is distributed on an
# "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
# KIND, either express or implied.  See the License for the
# specific language governing permissions and limitations
# under the License.

import sys
import xml.etree.ElementTree as ET
from pathlib import Path
from zipfile import ZipFile


def validate(repository, version):
    namespace = {"m": "http://maven.apache.org/POM/4.0.0"}
    poms = sorted(repository.rglob("*.pom"))
    if not poms:
        raise ValueError(f"No POMs found in {repository}")

    for pom in poms:
        project = ET.parse(pom).getroot()
        artifact = project.findtext("m:artifactId", namespaces=namespace)
        if project.findtext("m:groupId", namespaces=namespace) != "com.datastrato":
            raise ValueError(f"{pom}: unexpected group ID")
        if not artifact or not artifact.startswith("iceberg-"):
            raise ValueError(f"{pom}: unexpected artifact ID {artifact!r}")
        if project.findtext("m:version", namespaces=namespace) != version:
            raise ValueError(f"{pom}: unexpected version")
        for dependency in project.findall(".//m:dependency", namespace):
            if dependency.findtext("m:groupId", namespaces=namespace) == "com.datastrato":
                name = dependency.findtext("m:artifactId", namespaces=namespace)
                if not name or not name.startswith("iceberg-"):
                    raise ValueError(f"{pom}: unexpected dependency {name!r}")
                if dependency.findtext("m:version", namespaces=namespace) != version:
                    raise ValueError(f"{pom}: unexpected version for {name}")

    jars = sorted(repository.rglob("*.jar"))
    if not jars:
        raise ValueError(f"No JARs found in {repository}")

    for jar in jars:
        with ZipFile(jar) as archive:
            for name in ("META-INF/LICENSE", "META-INF/NOTICE"):
                if archive.namelist().count(name) != 1:
                    raise ValueError(f"{jar}: expected exactly one {name}")

            license_text = archive.read("META-INF/LICENSE").decode("utf-8")
            for required in (
                "Apache License",
                "Version 2.0, January 2004",
                f"Datastrato Experimental Iceberg {version}",
                "https://github.com/datastrato/iceberg",
                "This is not an official Apache Iceberg release.",
            ):
                if required not in license_text:
                    raise ValueError(f"{jar}: LICENSE missing {required!r}")

            notice_text = archive.read("META-INF/NOTICE").decode("utf-8")
            for required in ("The Apache Software Foundation", "Datastrato"):
                if required not in notice_text:
                    raise ValueError(f"{jar}: NOTICE missing {required!r}")

            build_info = archive.read("iceberg-build.properties").decode("utf-8")
            if f"git.build.version={version}" not in build_info.splitlines():
                raise ValueError(f"{jar}: unexpected build version")

    print(f"Validated Maven coordinates in {len(poms)} POMs and licensing in {len(jars)} JARs")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(f"Usage: {sys.argv[0]} REPOSITORY VERSION")
    validate(Path(sys.argv[1]), sys.argv[2])
