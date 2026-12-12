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
