// seatlock-gitops CI: every branch's chart and ArgoCD manifests are linted, rendered and schema-checked
// (scripts/validate.sh) before ArgoCD can sync them. Job `seatlock-gitops`, defined as code in the app repo
// (seatlock/devtools/jenkins/casc/casc.yaml). Branches named renovate/* are discovered but only built by hand.
// The tools run in images pinned by digest (the same pins as in validate.sh), so a laptop and CI check alike.
pipeline {
    agent any
    options {
        timestamps()
        timeout(time: 15, unit: 'MINUTES')
        buildDiscarder(logRotator(numToKeepStr: '20'))
        disableConcurrentBuilds()
    }
    environment {
        HELM_IMAGE = 'alpine/helm:4.3.2@sha256:a3b9d617c0c30a6c488cebb429c4ba83995a26dc2184599af5fd408a361b2e67'
        KUBECONFORM_IMAGE = 'ghcr.io/yannh/kubeconform:v0.8.0-alpine@sha256:6b90a5f23d846140ce0194fe050b1995e546eba938f3a6bf10c039dd5e24588f'
    }
    stages {
        stage('Lint & render') {
            steps {
                script {
                    // helm needs writable cache/config dirs: the workspace's temp dir, not the container's HOME
                    docker.image(env.HELM_IMAGE).inside('--entrypoint=') {
                        withEnv(["HELM_CACHE_HOME=${pwd(tmp: true)}/helm/cache", "HELM_CONFIG_HOME=${pwd(tmp: true)}/helm/config",
                                 "HELM_DATA_HOME=${pwd(tmp: true)}/helm/data"]) {
                            sh 'scripts/validate.sh render'
                        }
                    }
                }
            }
        }
        stage('Schema check (kubeconform)') {
            steps {
                script {
                    docker.image(env.KUBECONFORM_IMAGE).inside('--entrypoint=') {
                        sh 'PATH="/:$PATH" scripts/validate.sh check'
                    }
                }
            }
        }
    }
    post {
        always {
            archiveArtifacts artifacts: 'build/validate/*', allowEmptyArchive: true
        }
        cleanup {
            cleanWs()
        }
    }
}
