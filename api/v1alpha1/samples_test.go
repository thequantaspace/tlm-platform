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

package v1alpha1_test

import (
	"os"
	"path/filepath"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"sigs.k8s.io/controller-runtime/pkg/client"
)

var _ = Describe("Samples in deploy/samples", func() {
	files, err := filepath.Glob(filepath.Join("..", "..", "deploy", "samples", "*.yaml"))

	It("finds the samples", func() {
		Expect(err).NotTo(HaveOccurred())
		Expect(files).To(HaveLen(4))
	})

	for _, file := range files {
		It("creates, reads back and deletes "+filepath.Base(file), func() {
			data, readErr := os.ReadFile(file)
			Expect(readErr).NotTo(HaveOccurred())
			obj := fromYAML(string(data))

			Expect(k8sClient.Create(ctx, obj)).To(Succeed())

			got := &unstructured.Unstructured{}
			got.SetGroupVersionKind(obj.GroupVersionKind())
			Expect(k8sClient.Get(ctx, client.ObjectKeyFromObject(obj), got)).To(Succeed())

			Expect(k8sClient.Delete(ctx, obj)).To(Succeed())
		})
	}
})
