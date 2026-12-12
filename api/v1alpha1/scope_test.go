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
