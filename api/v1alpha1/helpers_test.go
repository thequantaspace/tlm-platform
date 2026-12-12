package v1alpha1_test

import (
	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/yaml"
)

// mutation changes a copy of a base object before a test submits it.
type mutation func(*unstructured.Unstructured)

// fromYAML parses one YAML document into an unstructured object, so that a field a test
// leaves out is truly absent. A typed struct would send "" or {} instead.
func fromYAML(doc string) *unstructured.Unstructured {
	obj := map[string]any{}
	Expect(yaml.Unmarshal([]byte(doc), &obj)).To(Succeed())
	return &unstructured.Unstructured{Object: obj}
}

// build returns a copy of base with every mutation applied in order.
func build(base *unstructured.Unstructured, muts ...mutation) *unstructured.Unstructured {
	obj := base.DeepCopy()
	for _, m := range muts {
		m(obj)
	}
	return obj
}

// set returns a mutation that sets the value at path.
func set(value any, path ...string) mutation {
	return func(o *unstructured.Unstructured) {
		Expect(unstructured.SetNestedField(o.Object, value, path...)).To(Succeed())
	}
}

// remove returns a mutation that deletes the field at path.
func remove(path ...string) mutation {
	return func(o *unstructured.Unstructured) {
		unstructured.RemoveNestedField(o.Object, path...)
	}
}

// expectInvalid asserts that the API server rejects obj as invalid and names fieldSubstr.
// It uses a server-side dry run, so nothing is stored and no cleanup is needed.
func expectInvalid(obj *unstructured.Unstructured, fieldSubstr string) {
	GinkgoHelper()
	err := k8sClient.Create(ctx, obj, client.DryRunAll)
	Expect(err).To(HaveOccurred())
	Expect(apierrors.IsInvalid(err)).To(BeTrue(), "expected an Invalid error, got: %v", err)
	Expect(err.Error()).To(ContainSubstring(fieldSubstr))
}

// expectValid asserts that the API server accepts obj in a dry run.
func expectValid(obj *unstructured.Unstructured) {
	GinkgoHelper()
	Expect(k8sClient.Create(ctx, obj, client.DryRunAll)).To(Succeed())
}

// createForReal stores obj and deletes it when the current spec ends.
func createForReal(obj *unstructured.Unstructured) {
	GinkgoHelper()
	Expect(k8sClient.Create(ctx, obj)).To(Succeed())
	DeferCleanup(func() {
		Expect(client.IgnoreNotFound(k8sClient.Delete(ctx, obj))).To(Succeed())
	})
}
