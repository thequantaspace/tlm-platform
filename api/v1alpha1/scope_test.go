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
	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	"k8s.io/apimachinery/pkg/api/meta"
	"k8s.io/apimachinery/pkg/runtime/schema"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

var _ = Describe("CRD scope", func() {
	DescribeTable("every kind is cluster-scoped",
		func(kind string) {
			gk := schema.GroupKind{Group: tlmv1alpha1.GroupVersion.Group, Kind: kind}
			mapping, err := k8sClient.RESTMapper().RESTMapping(gk, tlmv1alpha1.GroupVersion.Version)
			Expect(err).NotTo(HaveOccurred())
			Expect(mapping.Scope.Name()).To(Equal(meta.RESTScopeNameRoot))
		},
		Entry("Tenant", "Tenant"),
		Entry("ExtendedNamespace", "ExtendedNamespace"),
		Entry("ServiceBlueprint", "ServiceBlueprint"),
	)
})
