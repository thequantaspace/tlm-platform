/*
Copyright 2026 The TLM Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

// Package readiness decides whether a blueprint's child CR is ready (ADR 0001 decision 34): its
// readiness condition is True, it isn't Irreconcilable, and every workload of its Helm release has
// rolled out. The release's objects come from the child's status.deployedRelease.manifest.
package readiness

import (
	"bufio"
	"bytes"
	"errors"
	"fmt"
	"io"

	utilyaml "k8s.io/apimachinery/pkg/util/yaml"
	"sigs.k8s.io/yaml"
)

// ObjectRef names one object of a release.
type ObjectRef struct{ APIVersion, Kind, Namespace, Name string }

type manifestObject struct {
	APIVersion string `json:"apiVersion"`
	Kind       string `json:"kind"`
	Metadata   struct {
		Name      string `json:"name"`
		Namespace string `json:"namespace"`
	} `json:"metadata"`
}

// errManifest hides the YAML parser's message, which can quote the manifest.
var errManifest = errors.New("not a YAML object stream")

// ReleaseObjects lists the objects of a Helm release manifest that live in namespace. An object
// without metadata.namespace is in the release namespace. The error never quotes the manifest.
func ReleaseObjects(manifest, namespace string) ([]ObjectRef, error) {
	reader := utilyaml.NewYAMLReader(bufio.NewReader(bytes.NewBufferString(manifest)))
	var out []ObjectRef
	for doc := 1; ; doc++ {
		raw, err := reader.Read()
		if errors.Is(err, io.EOF) {
			return out, nil
		}
		if err != nil {
			return nil, fmt.Errorf("document %d: %w", doc, errManifest)
		}
		var obj manifestObject
		if err := yaml.Unmarshal(raw, &obj); err != nil {
			return nil, fmt.Errorf("document %d: %w", doc, errManifest)
		}
		if obj.Kind == "" && obj.APIVersion == "" {
			continue
		}
		if obj.Kind == "" || obj.APIVersion == "" || obj.Metadata.Name == "" {
			return nil, fmt.Errorf("document %d: object without apiVersion, kind or metadata.name", doc)
		}
		ns := obj.Metadata.Namespace
		if ns == "" {
			ns = namespace
		}
		if ns != namespace {
			continue
		}
		out = append(out, ObjectRef{APIVersion: obj.APIVersion, Kind: obj.Kind, Namespace: ns, Name: obj.Metadata.Name})
	}
}
