## Installation

Install the requirements

```
bundle install
```

Generate the Master Key (Only if it's your first install)

```
bin/rails credentials:edit
```

Apply the migrations

```
bin/rails db:migrate
```

Apply the seeds

```
bin/rails db:seed
```

Run the app on port 5001, where the `demo` app expects it

```
rails server -p 5001
```

